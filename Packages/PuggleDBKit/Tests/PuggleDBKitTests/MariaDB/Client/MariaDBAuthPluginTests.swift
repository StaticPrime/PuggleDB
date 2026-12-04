import CryptoKit
import Foundation
import Testing
@testable import PuggleDBKit

/// MariaDB’s own sign-in plug-ins, answered on a scripted MariaDB server.
@Suite("MariaDB sign-in plug-ins", .timeLimit(.minutes(1)))
struct MariaDBAuthPluginTests {
    typealias Server = MariaDBScriptedStream

    /// A 32-byte nonce that ends in a zero byte, as a server’s random one may.
    static let nonce: [UInt8] = Array(repeating: 0x5A, count: 31) + [0]

    @Test("ed25519 signs the server’s whole nonce, a last zero byte included, with the password’s key, and the sign-in ends with the OK: catches the nonce cut like a scramble")
    func ed25519() async throws {
        let server = Server(replies: [Server.authSwitch("client_ed25519", data: Self.nonce), Server.ok()])
        let outcome = try await server.signIn(password: "secret")
        #expect(outcome.passwordHash == nil, "nothing to prove")
        let answer = try #require(server.sent.last)
        #expect(answer.count == 64)
        let key = try Curve25519.Signing.PublicKey(rawRepresentation: MariaDBEd25519.publicKey(password: "secret"))
        #expect(key.isValidSignature(Data(answer), for: Data(Self.nonce)))
    }

    @Test("parsec asks for the salt with an empty packet, then sends its nonce and the signature of both nonces with the key PBKDF2-SHA512 makes from the salt, whether the salt comes as it is or after 0x01: catches parsec answered like ed25519")
    func parsec() async throws {
        let salt = Array(UInt8(1)...UInt8(18))
        for escaped in [false, true] {
            let settings = [UInt8(ascii: "P"), 1] + salt
            let server = Server(replies: [Server.authSwitch("parsec", data: Self.nonce), escaped ? [0x01] + settings : settings,
                                          Server.ok()])
            let outcome = try await server.signIn(password: "secret", provesCertificate: true)
            #expect(server.sent.count == 3 && server.sent[1].isEmpty, "the salt is asked for with an empty packet")
            let answer = server.sent[2]
            #expect(answer.count == 96)
            let seed = try MariaDBAuthPlugin.parsecSeed(password: "secret", salt: MariaDBAuthPlugin.ParsecSalt(settings))
            let key = try Curve25519.Signing.PrivateKey(rawRepresentation: seed).publicKey
            #expect(key.isValidSignature(Data(answer.suffix(64)), for: Data(Self.nonce + answer.prefix(32))), "escaped: \(escaped)")
            #expect(outcome.passwordHash == settings + Array(key.rawRepresentation), "what the server keeps: P, the factor, the salt, the key")
        }
        #expect(try MariaDBAuthPlugin.ParsecSalt([UInt8(ascii: "P"), 3] + salt).rounds == 8192)
    }

    @Test("parsec settings of another shape, another algorithm or more rounds than PuggleDB derives are refused in a sentence: catches a server that makes the Mac derive for minutes")
    func parsecRefusals() {
        let salt = [UInt8](repeating: 9, count: 18)
        let shapes: [[UInt8]] = [[UInt8(ascii: "P"), 0] + Array(salt.dropLast()), [UInt8(ascii: "Q"), 0] + salt, [UInt8(ascii: "P"), 11] + salt]
        for settings in shapes {
            #expect(throws: MySQLAuthError.self) { try MariaDBAuthPlugin.ParsecSalt(settings) }
        }
        #expect(throws: MySQLAuthError.self) {
            try MariaDBAuthPlugin.parsec(password: "x", serverNonce: [1, 2], salt: MariaDBAuthPlugin.ParsecSalt([UInt8(ascii: "P"), 0] + salt),
                                         clientNonce: MariaDBAuthPlugin.randomNonce())
        }
    }

    @Test("An account on GSSAPI is refused with a sentence, and a MySQL connection still refuses MariaDB’s plug-ins as ones it doesn’t know: catches MariaDB’s answers leaking into MySQL connections")
    func gssapiAndMySQLConnections() async throws {
        let gssapi = Server(replies: [Server.authSwitch("auth_gssapi_client", data: Array("puggledb/host@REALM".utf8) + [0])])
        await #expect(throws: MySQLAuthError(MariaDBAuthPlugin.gssapiRefusal)) { try await gssapi.signIn(password: "secret") }
        let mySQL = Server(replies: [Server.authSwitch("client_ed25519", data: Self.nonce)])
        await #expect(throws: MySQLAuthError("The server asked for the sign-in plug-in client_ed25519, which PuggleDB doesn’t know.")) {
            try await mySQL.signIn(password: "secret", mariaDB: false)
        }
    }

    @Test("While the certificate waits for the password’s proof, mysql_native_password gives what the server keeps of the password and a clear-text switch is refused before the password is sent: catches the password sent to a server not yet trusted")
    func waitingCertificate() async throws {
        let native = Server(isSecure: true, replies: [Server.ok(info: "\u{1}proof")])
        let outcome = try await native.signIn(password: "secret", provesCertificate: true)
        #expect(outcome.passwordHash == MariaDBAuthPlugin.nativePasswordHash("secret"))
        #expect(outcome.ok.info == "\u{1}proof")
        let clear = Server(isSecure: true, replies: [Server.authSwitch("mysql_clear_password", data: [0]), Server.ok()])
        await #expect(throws: MariaDBUnprovenCertificate.self) { try await clear.signIn(password: "secret", provesCertificate: true) }
        #expect(!clear.sent.contains { $0.starts(with: Array("secret".utf8)) })
        let cleartextFirst = Server(plugin: "mysql_clear_password", isSecure: true, replies: [Server.ok()])
        await #expect(throws: MariaDBUnprovenCertificate.self) { try await cleartextFirst.signIn(password: "secret", provesCertificate: true) }
        #expect(cleartextFirst.sent.isEmpty)
        let ed25519 = Server(isSecure: true, replies: [Server.authSwitch("client_ed25519", data: Self.nonce), Server.ok()])
        #expect(try await ed25519.signIn(password: "secret", provesCertificate: true).passwordHash == MariaDBEd25519.publicKey(password: "secret"))
        let empty = Server(isSecure: true, replies: [Server.ok()])
        #expect(try await empty.signIn(password: "", provesCertificate: true).passwordHash == nil, "an empty password proves nothing")
    }

    @Test("An IAM token on a MariaDB connection (Amazon RDS for MariaDB) goes in clear text only over TLS: catches the token sent without TLS or refused with it")
    func iamToken() async throws {
        let token = "rds.example.com:3306/?Action=connect&DBUser=jane&X-Amz-Signature=abc"
        let secure = Server(isSecure: true, replies: [Server.authSwitch("mysql_clear_password", data: [0]), Server.ok()])
        _ = try await secure.signIn(password: token, isIAMToken: true)
        #expect(secure.sent.last == Array(token.utf8) + [0])
        let plain = Server(replies: [Server.authSwitch("mysql_clear_password", data: [0])])
        await #expect(throws: MySQLAuthError("The server asked for the IAM token in clear text without TLS, and PuggleDB sends it only over TLS. Choose a TLS mode other than Disabled.")) {
            try await plain.signIn(password: token, isIAMToken: true)
        }
        #expect(!plain.sent.contains { $0 == Array(token.utf8) + [0] })
    }
}
