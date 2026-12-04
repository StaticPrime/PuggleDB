import Foundation
import Testing
@testable import PuggleDBKit

/// The protocol's messages, SCRAM, MD5 and the IAM token, without a server.
@Suite("PostgreSQL wire protocol")
struct PGWireTests {
    // MARK: Messages

    @Test("The startup message lists the parameters after protocol 3.0, and ends with a NUL")
    func startup() {
        let message = PGFrontend.startup([("user", "alice"), ("database", "shop")])
        let expected: [UInt8] = [0, 0, 0, 34, 0, 3, 0, 0] + Array("user\0alice\0database\0shop\0\0".utf8)
        #expect(message == expected)
        #expect(PGFrontend.sslRequest == [0, 0, 0, 8, 0x04, 0xD2, 0x16, 0x2F])
        #expect(PGFrontend.cancelRequest(processID: 258, secretKey: [9, 8, 7, 6]) == [0, 0, 0, 16, 0x04, 0xD2, 0x16, 0x2E, 0, 0, 1, 2, 9, 8, 7, 6])
    }

    @Test("Bind sends text parameters with their lengths, -1 for NULL, and asks for text results")
    func bind() {
        let message = PGFrontend.bind(portal: "", statement: "s", parameters: ["42", nil, "é"])
        let expected: [UInt8] = [UInt8(ascii: "B"), 0, 0, 0, 29, 0, UInt8(ascii: "s"), 0, 0, 0, 0, 3, 0, 0, 0, 2, UInt8(ascii: "4"), UInt8(ascii: "2"),
                                 0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 2, 0xC3, 0xA9, 0, 0]
        #expect(message == expected)
        #expect(PGFrontend.execute(portal: "", maxRows: 100) == [UInt8(ascii: "E"), 0, 0, 0, 9, 0, 0, 0, 0, 100])
        #expect(PGFrontend.sync == [UInt8(ascii: "S"), 0, 0, 0, 4])
    }

    private func backend(_ type: Character, _ body: [UInt8]) -> [UInt8] {
        var writer = PGMessageWriter(type.asciiValue)
        writer.raw(body)
        return writer.finished()
    }

    @Test("Messages split across reads are put back together, and several in one read come out in order")
    func decoderFraming() throws {
        let bytes = backend("Z", [UInt8(ascii: "T")]) + backend("C", Array("SELECT 1\0".utf8)) + backend("Z", [UInt8(ascii: "E")])
        var decoder = PGMessageDecoder()
        var messages: [String] = []
        for byte in bytes {
            decoder.append([byte])
            while let message = try decoder.next() { messages.append(message.name) }
        }
        #expect(messages == ["ReadyForQuery", "CommandComplete", "ReadyForQuery"])
        #expect(decoder.bufferedCount == 0)
    }

    @Test("A row's NULLs, empty strings and UTF-8 text come through")
    func dataRow() throws {
        var body: [UInt8] = [0, 3]
        body += [0xFF, 0xFF, 0xFF, 0xFF]
        body += [0, 0, 0, 0]
        body += [0, 0, 0, 3] + Array("ün".utf8)
        var decoder = PGMessageDecoder()
        decoder.append(backend("D", body))
        guard case .dataRow(let row)? = try decoder.next() else { Issue.record("not a row"); return }
        #expect(row == [nil, "", "ün"])
    }

    @Test("A row description gives each column's table, number, type and modifier")
    func rowDescription() throws {
        var writer = PGMessageWriter(UInt8(ascii: "T"))
        writer.int16(1)
        writer.string("price")
        writer.int32(16_384)
        writer.int16(3)
        writer.int32(1700)
        writer.int16(-1)
        writer.int32(655_366)
        writer.int16(0)
        var decoder = PGMessageDecoder()
        decoder.append(writer.finished())
        guard case .rowDescription(let columns)? = try decoder.next() else { Issue.record("not a description"); return }
        #expect(columns == [PGColumn(name: "price", tableOID: 16_384, columnNumber: 3, typeOID: 1700, typeModifier: 655_366)])
    }

    @Test("An error keeps every field the server sends")
    func errorFields() throws {
        var body: [UInt8] = []
        for (code, value) in [("S", "ERREUR"), ("V", "ERROR"), ("C", "23505"), ("M", "duplicate key"), ("D", "Key (id)=(1) exists."), ("H", "Use another id."),
                              ("P", "15"), ("p", "3"), ("q", "SELECT 1"), ("W", "SQL function \"f\""), ("s", "public"), ("t", "orders"), ("c", "id"),
                              ("d", "integer"), ("n", "orders_pkey"), ("F", "nbtinsert.c"), ("L", "666"), ("R", "_bt_check_unique")] {
            body += Array(code.utf8) + Array(value.utf8) + [0]
        }
        body.append(0)
        var decoder = PGMessageDecoder()
        decoder.append(backend("E", body))
        guard case .errorResponse(let notice)? = try decoder.next() else { Issue.record("not an error"); return }
        #expect(notice == PGNotice(
            severity: "ERROR", code: "23505", message: "duplicate key", detail: "Key (id)=(1) exists.", hint: "Use another id.", position: 15,
            schema: "public", table: "orders", column: "id", constraint: "orders_pkey", context: "SQL function \"f\"", localizedSeverity: "ERREUR",
            dataType: "integer", internalPosition: 3, internalQuery: "SELECT 1", file: "nbtinsert.c", line: 666, routine: "_bt_check_unique"
        ))
        #expect(PGError(notice).errorDescription == "duplicate key\nKey (id)=(1) exists.\nHint: Use another id.")
    }

    @Test("Each sign-in request reads as itself")
    func authenticationRequests() throws {
        func request(_ body: [UInt8]) throws -> PGAuthenticationRequest? {
            var decoder = PGMessageDecoder()
            decoder.append(backend("R", body))
            if case .authentication(let request)? = try decoder.next() { return request }
            return nil
        }
        #expect(try request([0, 0, 0, 0]) == .ok)
        #expect(try request([0, 0, 0, 3]) == .cleartextPassword)
        #expect(try request([0, 0, 0, 5, 1, 2, 3, 4]) == .md5Password(salt: [1, 2, 3, 4]))
        #expect(try request([0, 0, 0, 10] + Array("SCRAM-SHA-256-PLUS\0SCRAM-SHA-256\0\0".utf8)) == .sasl(mechanisms: ["SCRAM-SHA-256-PLUS", "SCRAM-SHA-256"]))
        #expect(try request([0, 0, 0, 11, 7]) == .saslContinue([7]))
        #expect(try request([0, 0, 0, 7]) == .gss)
        #expect(try request([0, 0, 0, 99]) == .unknown(99))
    }

    @Test("Lengths that can't be right, and messages that end early, are protocol errors")
    func malformed() {
        var negative = PGMessageDecoder()
        negative.append([UInt8(ascii: "Z"), 0xFF, 0xFF, 0xFF, 0xFF, 0])
        #expect(throws: PGProtocolError.self) { _ = try negative.next() }
        var short = PGMessageDecoder()
        short.append([UInt8(ascii: "Z"), 0, 0, 0, 2])
        #expect(throws: PGProtocolError.self) { _ = try short.next() }
        var truncated = PGMessageDecoder()
        truncated.append(backend("D", [0, 1, 0, 0, 0, 9, 65]))
        #expect(throws: PGProtocolError.self) { _ = try truncated.next() }
        var status = PGMessageDecoder()
        status.append(backend("Z", [UInt8(ascii: "Q")]))
        #expect(throws: PGProtocolError.self) { _ = try status.next() }
    }

    // MARK: SCRAM

    @Test("SCRAM-SHA-256 matches RFC 7677's example, both proofs")
    func scramVector() throws {
        var client = PGSCRAMClient(password: "pencil", binding: .none, username: "user", clientNonce: "rOprNGfwEbeRWgbNEkqO")
        #expect(client.clientFirstMessage == "n,,n=user,r=rOprNGfwEbeRWgbNEkqO")
        let final = try client.clientFinalMessage(serverFirst: "r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,s=W22ZaJ0SNY7soEsUEjb6gQ==,i=4096")
        #expect(final == "c=biws,r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,p=dHzbZapWIk4jUhN+Ute9ytag9zjfMHgsqmmiz7AndVQ=")
        try client.verifyServerFinal("v=6rriTRBi23WpRR/wtup+mMhUZUn/dB5nLTJRsjl95G4=")
        #expect(throws: PGSCRAMClient.Failure.serverSignatureMismatch) { try client.verifyServerFinal("v=AAAATRBi23WpRR/wtup+mMhUZUn/dB5nLTJRsjl95G4=") }
        #expect(throws: PGSCRAMClient.Failure.serverError("invalid-proof")) { try client.verifyServerFinal("e=invalid-proof") }
    }

    @Test("PostgreSQL's SCRAM leaves the user name out, and channel binding goes into c=")
    func scramBinding() throws {
        var unbound = PGSCRAMClient(password: "pencil", binding: .none, clientNonce: "abc")
        #expect(unbound.clientFirstMessage == "n,,n=,r=abc")
        #expect(try unbound.clientFinalMessage(serverFirst: "r=abcdef,s=c2FsdA==,i=4096").hasPrefix("c=biws,r=abcdef,p="))
        var unsupported = PGSCRAMClient(password: "pencil", binding: .unsupportedByServer, clientNonce: "abc")
        #expect(unsupported.clientFirstMessage == "y,,n=,r=abc")
        #expect(try unsupported.clientFinalMessage(serverFirst: "r=abcdef,s=c2FsdA==,i=4096").hasPrefix("c=eSws,r=abcdef,p="))
        let hash: [UInt8] = Array(repeating: 0xAB, count: 32)
        var bound = PGSCRAMClient(password: "pencil", binding: .endPoint(hash), clientNonce: "abc")
        #expect(bound.mechanism == "SCRAM-SHA-256-PLUS")
        #expect(bound.clientFirstMessage == "p=tls-server-end-point,,n=,r=abc")
        let expected = Data(Array("p=tls-server-end-point,,".utf8) + hash).base64EncodedString()
        #expect(try bound.clientFinalMessage(serverFirst: "r=abcdef,s=c2FsdA==,i=4096").hasPrefix("c=\(expected),r=abcdef,p="))
    }

    @Test("A server nonce that isn't the client's, too few iterations or a malformed message stop SCRAM")
    func scramRefusals() {
        var client = PGSCRAMClient(password: "pencil", binding: .none, clientNonce: "abc")
        #expect(throws: PGSCRAMClient.Failure.nonceMismatch) { _ = try client.clientFinalMessage(serverFirst: "r=xyz123,s=c2FsdA==,i=4096") }
        #expect(throws: PGSCRAMClient.Failure.tooFewIterations(1_000)) { _ = try client.clientFinalMessage(serverFirst: "r=abcdef,s=c2FsdA==,i=1000") }
        #expect(throws: PGSCRAMClient.Failure.self) { _ = try client.clientFinalMessage(serverFirst: "r=abcdef,i=4096") }
        #expect(throws: PGSCRAMClient.Failure.self) { _ = try client.clientFinalMessage(serverFirst: "m=ext,r=abcdef,s=c2FsdA==,i=4096") }
    }

    @Test("MD5 sign-in sends md5 and the salted double hash")
    func md5() {
        #expect(PGMD5.response(user: "alice", password: "pug", salt: [1, 2, 3, 4]) == "md5d86e4cf250fc913f75e60f0e0b5bee11")
    }

    // MARK: AWS IAM

    @Test("The RDS IAM token is a connect URL presigned for rds-db, as AWS's own tools make it")
    func rdsToken() throws {
        let date = try #require(ISO8601DateFormatter().date(from: "2026-11-28T12:00:00Z"))
        let credentials = AWSCredentials(accessKeyID: "AKIDEXAMPLE", secretAccessKey: "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY")
        let host = "mydb.abc123xyz.us-west-2.rds.amazonaws.com"
        #expect(PGRDSAuthToken.make(host: host, port: 5432, user: "alice", region: "us-west-2", credentials: credentials, date: date)
            == "\(host):5432/?Action=connect&DBUser=alice&X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Credential=AKIDEXAMPLE%2F20261128%2Fus-west-2%2Frds-db%2Faws4_request"
            + "&X-Amz-Date=20261128T120000Z&X-Amz-Expires=900&X-Amz-SignedHeaders=host&X-Amz-Signature=831704e776e3a57a24a11c86be092c3f4fe0511303df7c1c58ff4edd194d4568")
        var temporary = credentials
        temporary.sessionToken = "FQoGZXIvYXdzE+/token="
        #expect(PGRDSAuthToken.make(host: host, port: 5432, user: "alice", region: "us-west-2", credentials: temporary, date: date)
            .hasSuffix("&X-Amz-Security-Token=FQoGZXIvYXdzE%2B%2Ftoken%3D&X-Amz-SignedHeaders=host&X-Amz-Signature=87ba1e62aabcb1a58d15e40a7c7a6af2e2d51cf30dbab71132f8bd3061001f67"))
    }

    @Test("The RDS IAM token is signed and written for the host in lower case, however it's typed, as AWS writes an endpoint's name and its CLI signs it: catches a token signed for MyDB.… that the endpoint mydb.… doesn't match")
    func rdsTokenHostCase() throws {
        let date = try #require(ISO8601DateFormatter().date(from: "2026-11-28T12:00:00Z"))
        let credentials = AWSCredentials(accessKeyID: "AKIDEXAMPLE", secretAccessKey: "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY")
        let host = "mydb.abc123xyz.us-west-2.rds.amazonaws.com"
        let token = PGRDSAuthToken.make(host: "MyDB.ABC123xyz.US-West-2.rds.AmazonAWS.com", port: 5432, user: "alice", region: "us-west-2",
                                        credentials: credentials, date: date)
        // A second Signature Version 4, whose canonical request signs the header line host:mydb.abc123xyz.us-west-2.rds.amazonaws.com:5432.
        #expect(token == IndependentSigV4.connectToken(host: host, port: 5432, user: "alice", region: "us-west-2", credentials: credentials,
                                                       amzDate: "20261128T120000Z"))
        #expect(token.hasPrefix(host + ":5432/?Action=connect&DBUser=alice&")
            && token.hasSuffix("&X-Amz-Signature=831704e776e3a57a24a11c86be092c3f4fe0511303df7c1c58ff4edd194d4568"))
    }

    @Test("The region comes from an RDS host name")
    func rdsRegion() {
        #expect(PGRDSAuthToken.region(forHost: "mydb.abc123.us-east-1.rds.amazonaws.com") == "us-east-1")
        #expect(PGRDSAuthToken.region(forHost: "proxy-1.proxy-abc.eu-west-3.rds.amazonaws.com") == "eu-west-3")
        #expect(PGRDSAuthToken.region(forHost: "db.cluster-xyz.cn-north-1.rds.amazonaws.com.cn") == "cn-north-1")
        #expect(PGRDSAuthToken.region(forHost: "db.example.com") == nil)
        #expect(PGRDSAuthToken.region(forHost: "rds.amazonaws.com") == nil)
    }

    // MARK: Versions and type names

    @Test("The version number comes from the version text when the server doesn't say", arguments: [
        ("17.2", 170_002), ("16.4 (Debian 16.4-1.pgdg120+2)", 160_004), ("12.20", 120_020), ("18beta1", 180_000), ("9.6.24", 90_624), ("", 0),
    ])
    func versionNumbers(_ text: String, _ number: Int) {
        #expect(PGServerVersion.number(fromText: text) == number)
        #expect(PGServerVersion(number: number, text: text).major == number / 10_000)
    }

    @Test("The type lookup writes its numbers into the statement and reads the names back")
    func typeLookup() {
        let keys = [PGTypeNames.Key(oid: 16_385, modifier: -1), PGTypeNames.Key(oid: 1043, modifier: 259)]
        #expect(PGTypeNames.lookupSQL(keys) == "SELECT t.o, t.m, pg_catalog.format_type(t.o, t.m) FROM ROWS FROM (pg_catalog.unnest('{16385,1043}'::pg_catalog.oid[]), "
            + "pg_catalog.unnest('{-1,259}'::pg_catalog.int4[])) AS t(o, m)")
        let names = PGTypeNames()
        let columns = [PGColumn(name: "a", typeOID: 23), PGColumn(name: "b", typeOID: 1043, typeModifier: 259), PGColumn(name: "c", typeOID: 16_385)]
        #expect(names.missing(in: columns + columns, database: "shop") == [PGTypeNames.Key(oid: 1043, modifier: 259), PGTypeNames.Key(oid: 16_385, modifier: -1)])
        names.store(PGTypeNames.entries([["1043", "259", "character varying(255)"], ["16385", "-1", "public.mood"], ["bad"]]), database: "shop")
        #expect(names.named(columns, database: "shop").map(\.typeName) == ["integer", "character varying(255)", "public.mood"])
        #expect(names.missing(in: columns, database: "shop").isEmpty)
    }

    @Test("Type names are kept per database, even of two whose names differ only in how an accent is written; the built-in ones serve every database: catches a type's name looked up in one database given to the same OID in another, where it's another type")
    func typeNamesPerDatabase() {
        let composed = "caf\u{E9}", decomposed = "cafe\u{301}"
        let names = PGTypeNames()
        let columns = [PGColumn(name: "a", typeOID: 23), PGColumn(name: "m", typeOID: 16_385)]
        names.store([PGTypeNames.Key(oid: 16_385, modifier: -1): "public.mood"], database: composed)
        #expect(names.named(columns, database: composed).map(\.typeName) == ["integer", "public.mood"])
        #expect(names.missing(in: columns, database: decomposed) == [PGTypeNames.Key(oid: 16_385, modifier: -1)])
        #expect(names.named(columns, database: decomposed).map(\.typeName) == ["integer", ""])
        names.store([PGTypeNames.Key(oid: 16_385, modifier: -1): "public.color"], database: decomposed)
        #expect(names.named(columns, database: decomposed).map(\.typeName) == ["integer", "public.color"])
        #expect(names.named(columns, database: composed).map(\.typeName) == ["integer", "public.mood"])
        #expect(names.missing(in: columns, database: "postgres") == [PGTypeNames.Key(oid: 16_385, modifier: -1)])
    }
}
