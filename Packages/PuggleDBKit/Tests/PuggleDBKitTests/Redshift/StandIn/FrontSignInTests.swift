import CryptoKit
import Foundation
import Testing
@testable import PuggleDBKit
@testable import RedshiftStandIn

/// The arithmetic and messages of Redshift's sign-in requests, as the stand-in's fronts do them: code 5 (MD5), code 13
/// (the SHA-256 digest exchange) and code 14 (an identity provider's token).
@Suite("Redshift stand-in front: sign-in arithmetic")
struct RedshiftStandInFrontSignInTests {
    typealias Client = RedshiftStandInTestClient

    @Test("MD5: the reply is md5 and MD5(MD5(password ‖ user) ‖ salt), from the password or the kept form, as PostgreSQL's own clients compute it")
    func md5Reply() throws {
        let salt: [UInt8] = [0x9A, 0x01, 0xFF, 0x33]
        let expected = Client.md5Reply(password: "Puggle-Test-1", user: "puggle", salt: salt)
        #expect(RedshiftStandInSignIn.md5Reply(password: "Puggle-Test-1", user: "puggle", salt: salt) == expected)
        #expect(PGMD5.response(user: "puggle", password: "Puggle-Test-1", salt: salt) == expected)
        guard case .md5(let kept) = RedshiftStandInPasswordVerifier.md5(password: "Puggle-Test-1", user: "puggle") else {
            Issue.record("An MD5 user's password isn't kept in the MD5 form.")
            return
        }
        #expect(kept == "md5" + Client.hex(Insecure.MD5.hash(data: Array("Puggle-Test-1puggle".utf8))))
        #expect(RedshiftStandInSignIn.md5Reply(verifier: kept, salt: salt) == expected)
        #expect(RedshiftStandInSignIn.md5Reply(verifier: kept, salt: [0, 0, 0, 0]) != expected)
    }

    @Test("SHA-256: the kept hash of the documentation's example password with its salt is SHA-256(password ‖ salt bytes)")
    func sha256DocumentationExample() {
        let salt = Client.bytes(hex: "c721bff5d9042cf541ff7b9d48fa8a6e545c19a763e3710151f9513038b0f6c6")
        guard case .sha256(let digest, let kept) = RedshiftStandInPasswordVerifier.sha256(password: "Mypassword1", salt: salt) else {
            Issue.record("A SHA-256 user's password isn't kept in the SHA-256 form.")
            return
        }
        #expect(Client.hex(digest) == "821708135fcc42eb3afda85286dee0ed15c2c461d000291609f77eb113073ec2")
        #expect(kept == salt)
        guard case .sha256(_, let random) = RedshiftStandInPasswordVerifier.sha256(password: "Mypassword1") else { return }
        #expect(random.count == 32)
    }

    @Test("Code 13: the request carries algorithm 0, the salt and the server's nonce, each after its length, and the reply's digest is SHA-256(h1 ‖ server nonce ‖ client nonce)")
    func digestExchange() throws {
        let salt = Array(repeating: UInt8(7), count: 32)
        let nonce = Array(repeating: UInt8(9), count: 32)
        let request = RedshiftStandInSignIn.digestRequest(salt: salt, nonce: nonce)
        #expect(request.kind == "R")
        var reader = RedshiftStandInWireReader(request.body)
        #expect(try reader.int32() == 13)
        #expect(try reader.int32() == 0)
        #expect(try reader.int32() == 32)
        #expect(try reader.take(32) == salt)
        #expect(try reader.int32() == 32)
        #expect(try reader.take(32) == nonce)
        #expect(reader.isAtEnd)

        let h1 = Array(SHA256.hash(data: Array("Puggle-Sha-1".utf8) + salt))
        let clientNonce = Array(repeating: UInt8(3), count: 16)
        let digest = RedshiftStandInSignIn.digest(h1: h1, serverNonce: nonce, clientNonce: clientNonce)
        #expect(digest == Array(SHA256.hash(data: h1 + nonce + clientNonce)))

        var writer = RedshiftStandInWireWriter()
        writer.int32(32)
        writer.raw(digest)
        writer.int32(16)
        writer.raw(clientNonce)
        let reply = try RedshiftStandInSignIn.digestReply(writer.bytes)
        #expect(reply.digest == digest)
        #expect(reply.clientNonce == clientNonce)
        #expect(throws: RedshiftStandInWireError.self) { try RedshiftStandInSignIn.digestReply(writer.bytes + [0]) }
        #expect(throws: RedshiftStandInWireError.self) { try RedshiftStandInSignIn.digestReply(Array(writer.bytes.dropLast())) }
    }

    @Test("Code 14: the token is read with or without the trailing NUL one driver counts in its length, and only one NUL is dropped")
    func tokenMessage() {
        #expect(RedshiftStandInSignIn.token(Array("eyJ.a.b".utf8)) == "eyJ.a.b")
        #expect(RedshiftStandInSignIn.token(Array("eyJ.a.b".utf8) + [0]) == "eyJ.a.b")
        #expect(RedshiftStandInSignIn.token(Array("eyJ.a.b".utf8) + [0, 0]) == "eyJ.a.b\0")
        #expect(RedshiftStandInSignIn.token([]) == "")
    }

    @Test("A refused sign-in gets FATAL 28000 with PostgreSQL 8.0's sentence, and byte strings compare equal only when they are")
    func failureAndComparison() {
        let failure = RedshiftStandInSignIn.failure(user: "puggle")
        #expect(failure.value("S") == "FATAL")
        #expect(failure.value("C") == "28000")
        #expect(failure.value("M") == "password authentication failed for user \"puggle\"")
        #expect(RedshiftStandInSignIn.isEqual([1, 2, 3], [1, 2, 3]))
        #expect(!RedshiftStandInSignIn.isEqual([1, 2, 3], [1, 2, 4]))
        #expect(!RedshiftStandInSignIn.isEqual([1, 2, 3], [1, 2]))
    }

    @Test("A session's role password is derived from the user and the server's password, the same in every process and different for each user")
    func backendPasswords() {
        let configuration = RedshiftStandInConfiguration(backend: .init(password: "secret"), identity: nil)
        let other = RedshiftStandInConfiguration(backend: .init(password: "other"), identity: nil)
        let puggle = RedshiftStandInState.backendPassword(for: "puggle", configuration: configuration)
        #expect(puggle.hasPrefix("rs-") && puggle.count == 43)
        #expect(puggle == RedshiftStandInState.backendPassword(for: "puggle", configuration: configuration))
        #expect(puggle != RedshiftStandInState.backendPassword(for: "puggle_sha", configuration: configuration))
        #expect(puggle != RedshiftStandInState.backendPassword(for: "puggle", configuration: other))
    }
}
