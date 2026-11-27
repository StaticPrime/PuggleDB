import Foundation
import Testing
@testable import PuggleDBKit

/// SCRAM sign-in against the sample server, checked for real: the server verifies the client's proof and proves
/// itself with its signature. The primitives are checked against published test vectors first.
@Suite("Sample server: SCRAM authentication")
struct ScramTests {
    /// The client side of SCRAM, as a driver runs it.
    struct Client {
        var mechanism: SampleUser.Mechanism
        var username: String
        var password: String
        var nonce: String

        var firstBare: String { "n=\(username),r=\(nonce)" }
        var first: String { "n,," + firstBare }

        /// The final message, and the server signature the client expects back.
        func final(serverFirst: String) throws -> (message: String, serverSignature: String) {
            let attributes = Dictionary(uniqueKeysWithValues: Scram.attributes(serverFirst).map { ($0.name, $0.value) })
            let combinedNonce = try #require(attributes["r"])
            let salt = try #require(attributes["s"].flatMap { Data(base64Encoded: $0) })
            let iterations = try #require(attributes["i"].flatMap { Int($0) })
            let salted = Scram.saltedPassword(mechanism, password: password, username: username, salt: Array(salt), iterations: iterations)
            let clientKey = Scram.hmac(mechanism, key: salted, data: Array("Client Key".utf8))
            let storedKey = Scram.hash(mechanism, clientKey)
            let withoutProof = "c=biws,r=\(combinedNonce)"
            let authMessage = Array((firstBare + "," + serverFirst + "," + withoutProof).utf8)
            let signature = Scram.hmac(mechanism, key: storedKey, data: authMessage)
            let proof = zip(clientKey, signature).map { $0 ^ $1 }
            let serverKey = Scram.hmac(mechanism, key: salted, data: Array("Server Key".utf8))
            let serverSignature = Scram.hmac(mechanism, key: serverKey, data: authMessage)
            return (withoutProof + ",p=" + Data(proof).base64EncodedString(), "v=" + Data(serverSignature).base64EncodedString())
        }
    }

    @Test("SCRAM-SHA-256 matches RFC 7677's test vector")
    func sha256Vector() throws {
        let client = Client(mechanism: .scramSHA256, username: "user", password: "pencil", nonce: "rOprNGfwEbeRWgbNEkqO")
        let final = try client.final(serverFirst: "r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,s=W22ZaJ0SNY7soEsUEjb6gQ==,i=4096")
        #expect(final.message == "c=biws,r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,p=dHzbZapWIk4jUhN+Ute9ytag9zjfMHgsqmmiz7AndVQ=")
        #expect(final.serverSignature == "v=6rriTRBi23WpRR/wtup+mMhUZUn/dB5nLTJRsjl95G4=")
    }

    @Test("SCRAM-SHA-1 with MongoDB's password digest matches the driver specification's test vector")
    func sha1Vector() throws {
        let client = Client(mechanism: .scramSHA1, username: "user", password: "pencil", nonce: "fyko+d2lbbFgONRv9qkxdawL")
        let final = try client.final(serverFirst: "r=fyko+d2lbbFgONRv9qkxdawLHo+Vgk7qvUOKUwuWLIWg4l/9SraGMHEE,s=rQ9ZY3MntBeuP3E1TDVC4w==,i=10000")
        #expect(final.message == "c=biws,r=fyko+d2lbbFgONRv9qkxdawLHo+Vgk7qvUOKUwuWLIWg4l/9SraGMHEE,p=MC2T8BvbmWRckDw8oWl5IVghwCY=")
        #expect(final.serverSignature == "v=UMWeI25JD1yNYZRMpZ4VHvhZ9e0=")
    }

    private static let serverNonce = "c2FtcGxlLXNlcnZlci1ub25jZQ"

    private static func server() throws -> InMemoryMongoServer {
        try SampleTest.server(collections: ["pets": [#"{ _id: 1, name: "Biscuit" }"#]],
                              users: [SampleUser(username: "pug", password: "wrinkles")], nonce: serverNonce)
    }

    private static func payload(_ text: String) -> BSONValue {
        .binary(BSONBinary(subtype: 0, data: Data(text.utf8)))
    }

    private static func text(_ value: BSONValue?) -> String {
        guard case .binary(let binary)? = value else { return "" }
        return String(decoding: binary.data, as: UTF8.self)
    }

    private static func signIn(_ handler: some MongoCommandHandler, mechanism: SampleUser.Mechanism, password: String,
                               skipEmptyExchange: Bool = true) async throws -> BSONDocument {
        let client = Client(mechanism: mechanism, username: "pug", password: password, nonce: "Y2xpZW50LW5vbmNl")
        var start: BSONDocument = ["saslStart": .int32(1), "mechanism": .string(mechanism.rawValue), "payload": payload(client.first)]
        if skipEmptyExchange { start.append("options", .document(["skipEmptyExchange": .bool(true)])) }
        let first = await SampleTest.run(handler, start, on: "admin")
        guard SampleTest.isOK(first) else { return first }
        #expect(first["done"] == .bool(false))
        let serverFirst = text(first["payload"])
        #expect(serverFirst.hasPrefix("r=Y2xpZW50LW5vbmNl\(serverNonce),s="))
        #expect(serverFirst.hasSuffix(mechanism == .scramSHA1 ? ",i=10000" : ",i=15000"))
        let final = try client.final(serverFirst: serverFirst)
        let reply = await SampleTest.run(handler, [
            "saslContinue": .int32(1), "conversationId": first["conversationId"] ?? .null, "payload": payload(final.message),
        ], on: "admin")
        guard SampleTest.isOK(reply) else { return reply }
        #expect(text(reply["payload"]) == final.serverSignature)
        if !skipEmptyExchange {
            #expect(reply["done"] == .bool(false))
            let last = await SampleTest.run(handler, [
                "saslContinue": .int32(1), "conversationId": first["conversationId"] ?? .null, "payload": payload(""),
            ], on: "admin")
            #expect(last["done"] == .bool(true))
            return last
        }
        #expect(reply["done"] == .bool(true))
        return reply
    }

    @Test("Before signing in only the handshake runs; a correct SCRAM-SHA-256 proof opens everything")
    func signInWithSHA256() async throws {
        let server = try Self.server()
        let refused = try await SampleTest.run(server, #"{ find: "pets" }"#)
        #expect(refused == [
            "ok": .double(0), "errmsg": .string("Command find requires authentication"), "code": .int32(13), "codeName": .string("Unauthorized"),
        ])
        let hello = try await SampleTest.run(server, #"{ hello: 1, saslSupportedMechs: "admin.pug" }"#, on: "admin")
        #expect(hello["saslSupportedMechs"] == .array([.string("SCRAM-SHA-1"), .string("SCRAM-SHA-256")]))
        let stranger = try await SampleTest.run(server, #"{ hello: 1, saslSupportedMechs: "admin.cat" }"#, on: "admin")
        #expect(stranger["saslSupportedMechs"] == nil)
        #expect(SampleTest.isOK(try await SampleTest.run(server, "{ ping: 1 }")))

        let reply = try await Self.signIn(server, mechanism: .scramSHA256, password: "wrinkles")
        #expect(SampleTest.isOK(reply))
        #expect(SampleTest.batch(try await SampleTest.run(server, #"{ find: "pets" }"#)) == [["_id": .int32(1), "name": .string("Biscuit")]])
        let status = try await SampleTest.run(server, "{ connectionStatus: 1 }")
        #expect(status["authInfo"]?.documentValue?["authenticatedUsers"] == .array([.document(["user": .string("pug"), "db": .string("admin")])]))
        _ = try await SampleTest.run(server, "{ logout: 1 }")
        #expect(try await SampleTest.run(server, #"{ find: "pets" }"#)["code"] == .int32(13))
    }

    @Test("SCRAM-SHA-1 signs in too, with the extra empty round trip when the client doesn't skip it")
    func signInWithSHA1() async throws {
        let server = try Self.server()
        let reply = try await Self.signIn(server, mechanism: .scramSHA1, password: "wrinkles", skipEmptyExchange: false)
        #expect(SampleTest.isOK(reply))
        #expect(SampleTest.isOK(try await SampleTest.run(server, #"{ count: "pets" }"#)))
    }

    @Test("A wrong password, an unknown user or mechanism, or a stale conversation is refused")
    func refusals() async throws {
        let server = try Self.server()
        let wrong = try await Self.signIn(server, mechanism: .scramSHA256, password: "snorts")
        #expect(wrong == ["ok": .double(0), "errmsg": .string("Authentication failed."), "code": .int32(18), "codeName": .string("AuthenticationFailed")])
        #expect(try await SampleTest.run(server, #"{ find: "pets" }"#)["code"] == .int32(13))
        let unknownUser = await SampleTest.run(server, [
            "saslStart": .int32(1), "mechanism": .string("SCRAM-SHA-256"), "payload": Self.payload("n,,n=cat,r=abc"),
        ], on: "admin")
        #expect(unknownUser["code"] == .int32(18))
        let wrongDatabase = await SampleTest.run(server, [
            "saslStart": .int32(1), "mechanism": .string("SCRAM-SHA-256"), "payload": Self.payload("n,,n=pug,r=abc"),
        ], on: "pets")
        #expect(wrongDatabase["code"] == .int32(18))
        let plain = await SampleTest.run(server, ["saslStart": .int32(1), "mechanism": .string("PLAIN"), "payload": Self.payload("x")], on: "admin")
        #expect(plain["code"] == .int32(334))
        let stale = await SampleTest.run(server, ["saslContinue": .int32(1), "conversationId": .int32(77), "payload": Self.payload("")], on: "admin")
        #expect(stale["code"] == .int32(17))
    }

    @Test("Each opened connection signs in on its own")
    func separateConnections() async throws {
        let server = try Self.server()
        let first = await server.openConnection()
        let second = await server.openConnection()
        #expect(first.id != second.id)
        #expect(SampleTest.isOK(try await Self.signIn(first, mechanism: .scramSHA256, password: "wrinkles")))
        #expect(SampleTest.isOK(await SampleTest.run(first, ["find": .string("pets")])))
        #expect(await SampleTest.run(second, ["find": .string("pets")])["code"] == .int32(13))
        let hello = await SampleTest.run(second, ["hello": .int32(1)], on: "admin")
        #expect(hello["connectionId"] == .integer(second.id))
    }

    @Test("Speculative authentication starts the conversation inside hello")
    func speculativeAuthentication() async throws {
        let server = try Self.server()
        let client = Client(mechanism: .scramSHA256, username: "pug", password: "wrinkles", nonce: "c3BlY3VsYXRpdmU")
        let hello = await SampleTest.run(server, [
            "hello": .int32(1),
            "speculativeAuthenticate": .document([
                "saslStart": .int32(1), "mechanism": .string("SCRAM-SHA-256"), "payload": Self.payload(client.first), "db": .string("admin"),
                "options": .document(["skipEmptyExchange": .bool(true)]),
            ]),
        ], on: "admin")
        let speculative = try #require(hello["speculativeAuthenticate"]?.documentValue)
        #expect(speculative["ok"] == nil)
        let final = try client.final(serverFirst: Self.text(speculative["payload"]))
        let reply = await SampleTest.run(server, [
            "saslContinue": .int32(1), "conversationId": speculative["conversationId"] ?? .null, "payload": Self.payload(final.message),
        ], on: "admin")
        #expect(reply["done"] == .bool(true))
        #expect(Self.text(reply["payload"]) == final.serverSignature)
        #expect(SampleTest.isOK(try await SampleTest.run(server, #"{ find: "pets" }"#)))
    }

    @Test("With a fixed nonce the server's first message is the same on every run")
    func deterministicServerFirst() async throws {
        var messages: [String] = []
        for _ in 0..<2 {
            let server = try Self.server()
            let reply = await SampleTest.run(server, [
                "saslStart": .int32(1), "mechanism": .string("SCRAM-SHA-256"), "payload": Self.payload("n,,n=pug,r=abc"),
            ], on: "admin")
            messages.append(Self.text(reply["payload"]))
        }
        #expect(messages[0] == messages[1])
        #expect(messages[0].hasPrefix("r=abc\(Self.serverNonce),s="))
    }
}
