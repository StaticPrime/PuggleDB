import Foundation
import Testing
@testable import PuggleDBKit

/// TDS on the wire: packets, PRELOGIN and its encryption rules, LOGIN7, requests, and the token reader, checked against
/// the byte vectors in the protocol’s specification and against responses cut into packets at every boundary.
@Suite("SQL Server TDS wire", .timeLimit(.minutes(1)))
struct TDSWireTests {
    /// Bytes from a hex dump, spaces ignored.
    static func bytes(_ hex: String) -> [UInt8] {
        let digits = Array(hex.filter(\.isHexDigit))
        return stride(from: 0, to: digits.count - 1, by: 2).compactMap { UInt8(String(digits[$0...$0 + 1]), radix: 16) }
    }

    // MARK: Packets

    @Test("A message is cut into packets of the negotiated size with EOM only on the last, and a reset goes on the first: catches a short packet the server disconnects for")
    func packets() {
        let payload = [UInt8](repeating: 7, count: 1_200)
        let packets = TDSPackets.split(payload, type: .sqlBatch, size: 512, firstStatus: .resetConnection)
        #expect(packets.map(\.count) == [512, 512, 200])
        #expect(packets.map { $0[1] } == [0x08, 0x00, 0x01])
        #expect(packets.map { $0[6] } == [1, 2, 3])
        #expect(packets.map { Int($0[2]) << 8 | Int($0[3]) } == [512, 512, 200])
        // Exactly one packet's worth stays one packet, with EOM.
        #expect(TDSPackets.split([UInt8](repeating: 1, count: 504), type: .rpc, size: 512).map(\.count) == [512])
        #expect(TDSPackets.attention == Self.bytes("06 01 00 08 00 00 01 00"))
    }

    @Test("Received bytes become packets however they arrive, with the session ID from the header: catches a packet split across reads")
    func splitter() throws {
        let packet = Self.bytes("04 01 00 0B 00 33 01 00 AA BB CC")
        var splitter = TDSPacketSplitter()
        for byte in packet.prefix(10) {
            splitter.append([byte])
            #expect(try splitter.next() == nil)
        }
        splitter.append([packet[10]])
        let read = try #require(try splitter.next())
        #expect(read.payload == [0xAA, 0xBB, 0xCC] && read.sessionID == 0x33 && read.isEndOfMessage && read.type == 4)
        splitter.append([0x04, 0x01, 0x00, 0x04, 0x00, 0x00, 0x01, 0x00])
        #expect(throws: TDSProtocolError.self) { try splitter.next() }
    }

    // MARK: PRELOGIN

    @Test("PRELOGIN asks for encryption with every option in its place, as the generated example writes it: catches offsets counted from the packet start")
    func preloginRequest() {
        let payload = TDSPrelogin.request(encryption: .on, instance: "", fedAuthRequired: true, traceID: [UInt8](repeating: 0, count: 36))
        let packet = TDSPackets.split(payload, type: .prelogin, size: TDSPackets.initialSize)[0]
        let expected = Self.bytes("""
            12 01 00 5E 00 00 01 00 00 00 24 00 06 01 00 2A 00 01 02 00 2B 00 01 03 00 2C 00 04 04 00 30 00
            01 05 00 31 00 24 06 00 55 00 01 FF 01 00 00 00 00 00 01 00 00 00 00 00 00 00 00 00 00 00 00 00
            00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 01
            """)
        #expect(packet == expected)
    }

    @Test("A PRELOGIN answer reads its version, encryption and instance, and an answer pointing outside itself is refused: catches a corrupt answer read past its end")
    func preloginResponse() throws {
        let example = Self.bytes("00 00 1A 00 06 01 00 20 00 01 02 00 21 00 01 03 00 22 00 04 04 00 26 00 01 FF 09 00 00 00 00 00 01 00 B8 0D 00 00 01")
        let response = try TDSPrelogin.parse(example)
        #expect(response.majorVersion == 9 && response.encryption == 1 && response.instanceMatches && response.encryptionValue == .on)
        let mismatch = Self.bytes("00 00 0B 00 06 02 00 11 00 01 FF 10 00 0F A0 00 00 01")
        let other = try TDSPrelogin.parse(mismatch)
        #expect(other.instanceMatches == false && other.versionText == "16.0.4000")
        #expect(throws: TDSProtocolError.self) { try TDSPrelogin.parse(Self.bytes("00 00 40 00 06 FF")) }
        #expect(throws: TDSProtocolError.self) { try TDSPrelogin.parse([0xAA, 0x00]) }
    }

    @Test("Encryption follows the settings: Mandatory needs the server’s, Optional asks again rather than encrypting only the login, and checks only a forcing server’s certificate: catches a login sent in the clear")
    func encryptionOutcomes() {
        func outcome(_ sent: TDSPrelogin.Encryption, _ answer: TDSPrelogin.Encryption, _ setting: SQLServerEncryption, trusts: Bool = false) -> TDSPrelogin.Outcome {
            TDSPrelogin.outcome(sent: sent, answer: answer.rawValue, setting: setting, trustsCertificate: trusts, place: "db:1433")
        }
        #expect(TDSPrelogin.request(for: .mandatory, knownUnforced: false) == .on)
        #expect(TDSPrelogin.request(for: .optional, knownUnforced: false) == .off)
        #expect(TDSPrelogin.request(for: .optional, knownUnforced: true) == .on)
        #expect(outcome(.on, .on, .mandatory) == .encrypted(validates: true))
        #expect(outcome(.on, .required, .mandatory, trusts: true) == .encrypted(validates: false))
        guard case .refused(let sentence) = outcome(.on, .notSupported, .mandatory) else {
            Issue.record("Mandatory went on without encryption.")
            return
        }
        #expect(sentence.contains("doesn’t encrypt connections"))
        #expect(outcome(.off, .off, .optional) == .reconnectEncrypted)
        #expect(outcome(.off, .required, .optional) == .encrypted(validates: true))
        #expect(outcome(.off, .notSupported, .optional) == .unencrypted)
        #expect(outcome(.on, .on, .optional) == .encrypted(validates: false))
        #expect(outcome(.on, .notSupported, .optional) == .reconnectUnencrypted)
        #expect(outcome(.notSupported, .on, .strict) == .encrypted(validates: true))
    }

    // MARK: LOGIN7

    @Test("LOGIN7 lays out its fields, offsets, flags, scrambled password and feature extensions as the generated example: catches an offset or a length counted in bytes instead of characters")
    func login() {
        var request = TDSLogin.Request()
        request.packetSize = 4_096
        request.clientProgramVersion = 0x0700_0000
        request.processID = 0x1234
        request.hostName = "MAC"
        request.userName = "sa"
        request.password = "Passw0rd!"
        request.applicationName = "App"
        request.serverName = "db.example.com"
        request.interfaceName = "Swift"
        request.database = "master"
        request.features = [(0x0A, [])]
        let packet = TDSPackets.split(TDSLogin.message(request), type: .login7, size: TDSPackets.initialSize)[0]
        let expected = Self.bytes("""
            10 01 00 C4 00 00 01 00 BC 00 00 00 04 00 00 74 00 10 00 00 00 00 00 07 34 12 00 00 00 00 00 00
            E0 03 00 10 00 00 00 00 00 00 00 00 5E 00 03 00 64 00 02 00 68 00 09 00 7A 00 03 00 80 00 0E 00
            9C 00 04 00 A0 00 05 00 AA 00 00 00 AA 00 06 00 00 00 00 00 00 00 B6 00 00 00 B6 00 00 00 B6 00
            00 00 00 00 00 00 4D 00 41 00 43 00 73 00 61 00 A0 A5 B3 A5 92 A5 92 A5 D2 A5 A6 A5 82 A5 E3 A5
            B7 A5 41 00 70 00 70 00 64 00 62 00 2E 00 65 00 78 00 61 00 6D 00 70 00 6C 00 65 00 2E 00 63 00
            6F 00 6D 00 B6 00 00 00 53 00 77 00 69 00 66 00 74 00 6D 00 61 00 73 00 74 00 65 00 72 00 0A 00
            00 00 00 FF
            """)
        #expect(packet == expected)
        #expect(TDSLogin.obfuscate([0x61, 0x00]) == [0xB3, 0xA5])
    }

    @Test("A read-only intent sets its flag and asks for Azure’s read-only support, and every connection asks for UTF-8, json and vectors: catches an intent the server never sees")
    func loginFeatures() {
        var request = TDSLogin.Request()
        request.readOnlyIntent = true
        request.features = TDSLogin.standardFeatures(readOnlyIntent: true)
        let message = TDSLogin.message(request)
        #expect(message[0x1A] == 0x20)
        #expect(request.features.map(\.id) == [0x0A, 0x0D, 0x0E, 0x08])
        #expect(TDSLogin.standardFeatures(readOnlyIntent: false).map(\.id) == [0x0A, 0x0D, 0x0E])
    }

    @Test("Sign-in refusals read as sentences, a database that can’t be opened before the generic 18456, and an 18456 state the server gives adds its reason: catches a raw server error shown for a wrong password")
    func loginErrors() {
        func error(_ number: Int, state: Int = 1) -> TDSServerMessage {
            TDSServerMessage(isError: true, number: number, state: state, level: 14, text: "Login failed.", server: "", procedure: "", line: 1)
        }
        func describe(_ errors: [TDSServerMessage], database: String = "", method: TDSSignInMethod = .sqlLogin(user: "sa", password: ""),
                      unboundTLS: Bool = false) -> DatabaseError? {
            TDSLoginErrors.describe(errors, method: method, database: database, place: "db:1433", unboundTLS: unboundTLS) as? DatabaseError
        }
        let wrong = describe([error(18456)])?.errorDescription ?? ""
        #expect(wrong.contains("refused to sign in sa") && wrong.contains("user name or password is wrong"))
        let database = describe([error(4060), error(18456)], database: "shop")?.errorDescription ?? ""
        #expect(database.contains("can’t open “shop”"))
        let stated = describe([error(18456, state: 8)])?.errorDescription ?? ""
        #expect(stated.hasSuffix("The password is wrong."))
        #expect(describe([error(40613)])?.isConnectionFailure == true)
        let windows = NTLM.Credentials(user: "alice", domain: "PUGS", password: "")
        let unbound = describe([error(18456)], method: .ntlm(windows), unboundTLS: true)?.errorDescription ?? ""
        #expect(unbound.contains("refused the Windows sign-in for PUGS\\alice") && unbound.contains("Extended Protection is set to Required"))
        #expect(describe([error(18456)], method: .ntlm(windows))?.errorDescription?.contains("Extended Protection") == false)
        #expect(describe([error(18456, state: 104)], method: .kerberos(principal: nil))?.errorDescription?.hasSuffix("Microsoft Entra ID’s token wasn’t accepted.") == true)
        let expired = TDSLoginErrors.describe([error(18487)], method: .sqlLogin(user: "sa", password: ""), database: "", place: "db:1433", unboundTLS: false)
        #expect(expired as? SQLServerPasswordChangeRequired == SQLServerPasswordChangeRequired(user: "sa", server: "db:1433", hasExpired: true))
        #expect(describe([error(18487)], method: .ntlm(windows))?.errorDescription?.contains("has expired or must be changed") == true)
        #expect(describe([error(18471)])?.errorDescription?.contains("isn’t allowed to change its own password") == true)
    }

    // MARK: Requests

    @Test("Requests start with ALL_HEADERS carrying the transaction descriptor, and sp_executesql sends the statement, its declarations and typed values: catches a batch inside a transaction sent without it")
    func requests() throws {
        #expect(TDSRequests.allHeaders(transaction: 0) == Self.bytes("16 00 00 00 12 00 00 00 02 00 00 00 00 00 00 00 00 00 01 00 00 00"))
        #expect(Array(TDSRequests.allHeaders(transaction: 0x0102).dropFirst(10).prefix(8)) == [0x02, 0x01, 0, 0, 0, 0, 0, 0])
        let batch = TDSRequests.sqlBatch("SELECT 1", transaction: 0)
        #expect(Array(batch.dropFirst(22)) == Array("SELECT 1".utf16).flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] })
        let collation = SQLServerCollation(lcid: 0x0409, flags: 0x0D, version: 0, sortID: 52)
        let parameter = try TDSRPCParameter(name: "@id", text: "42", type: .int, collation: collation)
        #expect(parameter.typeInfo == [0x26, 0x04] && parameter.value == [0x04, 42, 0, 0, 0] && parameter.declaration == "int")
        let rpc = try TDSRequests.executeSQL("SELECT @id", parameters: [parameter], collation: collation, transaction: 0)
        #expect(Array(rpc[22..<28]) == [0xFF, 0xFF, 0x0A, 0x00, 0x00, 0x00])
        let declarations = Array("@id int".utf16).flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
        #expect(rpc.firstRange(of: declarations) != nil)
        #expect(Array(rpc.suffix(15)) == [0x03, 0x40, 0x00, 0x69, 0x00, 0x64, 0x00, 0x00, 0x26, 0x04, 0x04, 42, 0, 0, 0])
    }

    @Test("Text in a code page other than the database’s goes as Unicode, since a variable takes the database’s collation: catches Japanese text turned into question marks")
    func otherCodePageParameters() throws {
        let latin = SQLServerCollation(lcid: 0x0409, flags: 0x0D, version: 0, sortID: 52)
        let japanese = SQLServerCollation(lcid: 0x0411, flags: 0x0D, version: 0, sortID: 0)
        let foreign = try TDSRPCParameter(name: "@p", text: "日本語", type: .varchar(50, collation: japanese), collation: latin)
        #expect(foreign.declaration == "nvarchar(50)" && foreign.typeInfo.first == TDSTypeID.nVarChar.rawValue)
        let local = try TDSRPCParameter(name: "@p", text: "Crème", type: .varchar(50, collation: latin), collation: latin)
        #expect(local.declaration == "varchar(50)" && local.typeInfo.first == TDSTypeID.bigVarChar.rawValue)
    }

    // MARK: The token reader

    /// A response with every kind of token a run reads.
    static var response: [UInt8] {
        var writer = TDSWriter()
        // COLMETADATA: int NOT NULL "id", nullable nvarchar(10) "name", varbinary(max) "data".
        writer.raw([0x81, 0x03, 0x00])
        writer.raw([0, 0, 0, 0, 0x00, 0x00, 0x38])
        writer.bVarchar("id")
        writer.raw([0, 0, 0, 0, 0x01, 0x00, 0xE7, 0x14, 0x00, 0x09, 0x04, 0xD0, 0x00, 0x34])
        writer.bVarchar("name")
        writer.raw([0, 0, 0, 0, 0x01, 0x00, 0xA5, 0xFF, 0xFF])
        writer.bVarchar("data")
        // ROW: 1, "Pug", PLP of 5 bytes in chunks of 2 and 3.
        writer.raw([0xD1, 1, 0, 0, 0, 0x06, 0x00])
        writer.utf16("Pug")
        writer.raw([5, 0, 0, 0, 0, 0, 0, 0, 2, 0, 0, 0, 0x0A, 0x0B, 3, 0, 0, 0, 0x0C, 0x0D, 0x0E, 0, 0, 0, 0])
        // NBCROW: 2, NULL, NULL.
        writer.raw([0xD2, 0b0000_0110, 2, 0, 0, 0])
        writer.raw([0xFD, 0x11, 0x00, 0xC1, 0x00, 2, 0, 0, 0, 0, 0, 0, 0])
        // INFO, ENVCHANGE (database), RETURNSTATUS, RETURNVALUE, DONEPROC.
        var info = TDSWriter()
        info.int32(5701)
        info.uint8(2)
        info.uint8(0)
        info.usVarchar("Changed database context to 'shop'.")
        info.bVarchar("SRV")
        info.bVarchar("")
        info.int32(1)
        writer.uint8(0xAB)
        writer.uint16(UInt16(info.count))
        writer.raw(info.bytes)
        writer.raw(Self.bytes("E3 0F 00 01 04 73 00 68 00 6F 00 70 00 02 6D 00 61 00"))
        writer.raw([0x79, 7, 0, 0, 0])
        writer.uint8(0xAC)
        writer.uint16(1)
        writer.bVarchar("@out")
        writer.raw([0x01, 0, 0, 0, 0, 0, 0, 0x26, 0x04, 0x04, 42, 0, 0, 0])
        writer.raw([0xFE, 0x00, 0x00, 0xE0, 0x00, 0, 0, 0, 0, 0, 0, 0, 0])
        return writer.bytes
    }

    /// The tokens of `payload` sent in packets of `size` payload bytes.
    static func tokens(of payload: [UInt8], packetPayload size: Int, rows: TDSTokenReader.RowMode = .keep([])) async throws -> [String] {
        var packets: [TDSPacket] = []
        var offset = 0
        repeat {
            let end = min(offset + size, payload.count)
            packets.append(TDSPacket(type: 4, status: end == payload.count ? .endOfMessage : [], sessionID: 51, payload: Array(payload[offset..<end])))
            offset = end
        } while offset < payload.count
        let queue = LockedValue(packets)
        let reader = TDSTokenReader(source: {
            try queue.withLock { packets in
                guard !packets.isEmpty else { throw TDSProtocolError("no more packets") }
                return packets.removeFirst()
            }
        })
        reader.beginMessage()
        var tokens: [String] = []
        while let token = try await reader.nextToken(rows: rows) {
            tokens.append(Self.describe(token))
        }
        return tokens
    }

    static func describe(_ token: TDSToken) -> String {
        switch token {
        case .columnMetadata(let columns): "columns " + columns.map { "\($0.name):\($0.type.sqlTypeName)" }.joined(separator: ",")
        case .row(let values): "row " + values.map { $0.bytes.map { TDSWireText.hex($0) } ?? "NULL" }.joined(separator: ",")
            + (values.contains(where: \.isTruncated) ? " cut" : "")
        case .skippedRow: "skipped"
        case .done(let done): "done \(done.kind) \(done.status.rawValue) \(done.command) \(done.rowCount)"
        case .message(let message): "message \(message.number) \(message.text) \(message.server) \(message.line)"
        case .environment(let change): "environment \(change)"
        case .returnStatus(let status): "status \(status)"
        case .returnValue(let value): "output \(value.name) \(value.value.bytes.map { TDSWireText.hex($0) } ?? "NULL")"
        case .loginAck(let ack): "loginack \(ack.tdsVersionText)"
        case .featureAck(let features): "features \(features.keys.sorted())"
        case .sspi, .fedAuthInfo, .ignored: "other"
        }
    }

    @Test("Tokens read the same however the response is cut into packets, down to one byte each: catches a token that can’t resume across packets")
    func tokensAcrossPackets() async throws {
        let whole = try await Self.tokens(of: Self.response, packetPayload: Self.response.count)
        #expect(whole == [
            "columns id:int,name:nvarchar(10),data:varbinary(max)",
            "row 0x01000000,0x500075006700,0x0A0B0C0D0E",
            "row 0x02000000,NULL,NULL",
            "done done 17 193 2",
            "message 5701 Changed database context to 'shop'. SRV 1",
            "environment database(\"shop\")",
            "status 7",
            "output @out 0x2A000000",
            "done doneProc 0 224 0",
        ])
        for size in 1..<min(Self.response.count, 64) {
            #expect(try await Self.tokens(of: Self.response, packetPayload: size) == whole, "packets of \(size) bytes")
        }
    }

    @Test("Values keep only the bytes asked for and are marked cut, and skipped rows read past everything: catches a 2 GB value held in memory")
    func cappedAndSkippedValues() async throws {
        let capped = try await Self.tokens(of: Self.response, packetPayload: 7, rows: .keep([nil, 2, 3]))
        #expect(capped[1] == "row 0x01000000,0x5000,0x0A0B0C cut")
        let skipped = try await Self.tokens(of: Self.response, packetPayload: 5, rows: .skip)
        #expect(skipped[1] == "skipped" && skipped[2] == "skipped" && skipped[3] == "done done 17 193 2")
    }

    @Test("Routing and packet size changes read as the specification’s examples write them, and a token PuggleDB doesn’t know is a protocol error: catches a routing port read big-endian")
    func environmentChanges() async throws {
        let routing = Self.bytes("E3 24 00 14 1F 00 00 FD 2A 0D 00 6E 00 6F 00 64 00 65 00 31 00 2E 00 65 00 78 00 61 00 6D 00 70 00 6C 00 65 00 00 00")
        let packetSize = Self.bytes("E3 13 00 04 04 38 00 30 00 30 00 30 00 04 34 00 30 00 39 00 36 00")
        let tokens = try await Self.tokens(of: routing + packetSize, packetPayload: 3)
        #expect(tokens == ["environment routing(host: \"node1.example\", port: 11005, database: nil)", "environment packetSize(8000)"])
        await #expect(throws: TDSProtocolError.self) { _ = try await Self.tokens(of: [0x42, 0, 0], packetPayload: 3) }
        await #expect(throws: TDSProtocolError.self) { _ = try await Self.tokens(of: [0xD1, 1, 2], packetPayload: 3) }
    }

    @Test("LOGINACK reads its TDS version big-endian, and FEATUREEXTACK each feature until its terminator: catches TDS 7.4 read as 0x04000074")
    func loginTokens() async throws {
        var ack = TDSWriter()
        ack.uint8(1)
        ack.uint32BE(0x7400_0004)
        ack.bVarchar("Microsoft SQL Server")
        ack.raw([16, 0, 0x10, 0x27])
        var writer = TDSWriter()
        writer.uint8(0xAD)
        writer.uint16(UInt16(ack.count))
        writer.raw(ack.bytes)
        writer.raw([0xAE, 0x0A, 1, 0, 0, 0, 1, 0x0D, 1, 0, 0, 0, 1, 0xFF])
        let tokens = try await Self.tokens(of: writer.bytes, packetPayload: 4)
        #expect(tokens == ["loginack 7.4", "features [10, 13]"])
        let parsed = try TDSTokenReader.loginAck(ack.bytes)
        #expect(parsed.majorVersion == 16 && parsed.build == 0x1027 && parsed.programName == "Microsoft SQL Server")
    }

    @Test("Messages become the shared layer’s: errors from class 11, the line and procedure when there are some: catches PRINT shown as an error")
    func messages() {
        let print = TDSServerMessage(isError: false, number: 0, state: 1, level: 0, text: "hello", server: "SRV", procedure: "", line: 3).relationalMessage
        #expect(print.severity == .info && print.line == 3 && print.procedure == nil && print.server == "SRV")
        let error = TDSServerMessage(isError: true, number: 208, state: 1, level: 16, text: "Invalid object name 'x'.", server: "", procedure: "p", line: 0).relationalMessage
        #expect(error.severity == .error && error.code == "208" && error.line == nil && error.procedure == "p" && error.server == nil)
    }
}
