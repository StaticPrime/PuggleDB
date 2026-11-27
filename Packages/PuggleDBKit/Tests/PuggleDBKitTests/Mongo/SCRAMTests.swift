import Testing
@testable import PuggleDBKit

/// SCRAM conversations replayed against published examples with their fixed nonces: RFC 5802
/// (SHA-1), RFC 7677 (SHA-256), and the MongoDB authentication spec's vectors, which add
/// MongoDB's MD5 password digest for SCRAM-SHA-1.
@Suite("SCRAM")
struct SCRAMTests {
    struct Vector: Sendable, CustomTestStringConvertible {
        var name: String
        var variant: SCRAMConversation.Variant
        var preparedPassword: String
        var clientNonce: String
        var clientFirst: String
        var serverFirst: String
        var clientFinal: String
        var serverFinal: String
        var testDescription: String { name }
    }

    static let vectors: [Vector] = [
        Vector(
            name: "RFC 5802, SCRAM-SHA-1",
            variant: .sha1,
            preparedPassword: "pencil",
            clientNonce: "fyko+d2lbbFgONRv9qkxdawL",
            clientFirst: "n,,n=user,r=fyko+d2lbbFgONRv9qkxdawL",
            serverFirst: "r=fyko+d2lbbFgONRv9qkxdawL3rfcNHYJY1ZVvWVs7j,s=QSXCR+Q6sek8bf92,i=4096",
            clientFinal: "c=biws,r=fyko+d2lbbFgONRv9qkxdawL3rfcNHYJY1ZVvWVs7j,p=v0X8v3Bz2T0CJGbJQyF0X+HI4Ts=",
            serverFinal: "v=rmF9pqV8S7suAoZWja4dJRkFsKQ="
        ),
        Vector(
            name: "RFC 7677, SCRAM-SHA-256",
            variant: .sha256,
            preparedPassword: "pencil",
            clientNonce: "rOprNGfwEbeRWgbNEkqO",
            clientFirst: "n,,n=user,r=rOprNGfwEbeRWgbNEkqO",
            serverFirst: "r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,s=W22ZaJ0SNY7soEsUEjb6gQ==,i=4096",
            clientFinal: "c=biws,r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,p=dHzbZapWIk4jUhN+Ute9ytag9zjfMHgsqmmiz7AndVQ=",
            serverFinal: "v=6rriTRBi23WpRR/wtup+mMhUZUn/dB5nLTJRsjl95G4="
        ),
        Vector(
            name: "MongoDB auth spec, SCRAM-SHA-1",
            variant: .sha1,
            preparedPassword: SCRAMConversation.preparedPassword("pencil", username: "user", variant: .sha1),
            clientNonce: "fyko+d2lbbFgONRv9qkxdawL",
            clientFirst: "n,,n=user,r=fyko+d2lbbFgONRv9qkxdawL",
            serverFirst: "r=fyko+d2lbbFgONRv9qkxdawLHo+Vgk7qvUOKUwuWLIWg4l/9SraGMHEE,s=rQ9ZY3MntBeuP3E1TDVC4w==,i=10000",
            clientFinal: "c=biws,r=fyko+d2lbbFgONRv9qkxdawLHo+Vgk7qvUOKUwuWLIWg4l/9SraGMHEE,p=MC2T8BvbmWRckDw8oWl5IVghwCY=",
            serverFinal: "v=UMWeI25JD1yNYZRMpZ4VHvhZ9e0="
        ),
        Vector(
            name: "MongoDB auth spec, SCRAM-SHA-256",
            variant: .sha256,
            preparedPassword: SCRAMConversation.preparedPassword("pencil", username: "user", variant: .sha256),
            clientNonce: "rOprNGfwEbeRWgbNEkqO",
            clientFirst: "n,,n=user,r=rOprNGfwEbeRWgbNEkqO",
            serverFirst: "r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,s=W22ZaJ0SNY7soEsUEjb6gQ==,i=4096",
            clientFinal: "c=biws,r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,p=dHzbZapWIk4jUhN+Ute9ytag9zjfMHgsqmmiz7AndVQ=",
            serverFinal: "v=6rriTRBi23WpRR/wtup+mMhUZUn/dB5nLTJRsjl95G4="
        ),
    ]

    @Test("Each message matches the published conversation, and the server's signature checks out", arguments: vectors)
    func conversation(_ vector: Vector) throws {
        var conversation = SCRAMConversation(variant: vector.variant, username: "user", preparedPassword: vector.preparedPassword, clientNonce: vector.clientNonce)
        #expect(conversation.clientFirstMessage == vector.clientFirst)
        #expect(try conversation.clientFinalMessage(serverFirst: vector.serverFirst) == vector.clientFinal)
        try conversation.verifyServerFinal(vector.serverFinal)
    }

    @Test("SCRAM-SHA-1's password is MongoDB's MD5 digest of user:mongo:password, in lowercase hex")
    func sha1Digest() {
        #expect(SCRAMConversation.preparedPassword("pencil", username: "user", variant: .sha1) == "1c33006ec1ffd90f9cadcbcc0e118200")
    }

    @Test("SCRAM-SHA-256's password is SASLprepped, or used as typed when SASLprep refuses it")
    func sha256Preparation() {
        #expect(SCRAMConversation.preparedPassword("I\u{00AD}X", username: "user", variant: .sha256) == "IX")
        #expect(SCRAMConversation.preparedPassword("\u{2168}", username: "user", variant: .sha256) == "IX")
        #expect(SCRAMConversation.preparedPassword("bell\u{0007}", username: "user", variant: .sha256) == "bell\u{0007}")
    }

    @Test("= and , in a user name are escaped as =3D and =2C: catches a user name read as two attributes")
    func usernameEscaping() {
        #expect(SCRAMConversation.escapedUsername("a=b,c") == "a=3Db=2Cc")
        let conversation = SCRAMConversation(variant: .sha256, username: "a,b", preparedPassword: "p", clientNonce: "nonce")
        #expect(conversation.clientFirstMessage == "n,,n=a=2Cb,r=nonce")
    }

    @Test("A server signature that doesn't match is refused: catches signing in to a server that never knew the password")
    func wrongServerSignature() throws {
        let vector = Self.vectors[1]
        var conversation = SCRAMConversation(variant: .sha256, username: "user", preparedPassword: "pencil", clientNonce: vector.clientNonce)
        _ = try conversation.clientFinalMessage(serverFirst: vector.serverFirst)
        #expect(throws: SCRAMConversation.Failure.serverSignatureMismatch) {
            try conversation.verifyServerFinal("v=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=")
        }
        #expect(throws: SCRAMConversation.Failure.serverError("invalid-proof")) { try conversation.verifyServerFinal("e=invalid-proof") }
        #expect(throws: SCRAMConversation.Failure.self) { try conversation.verifyServerFinal("x=1") }
        let fresh = SCRAMConversation(variant: .sha256, username: "user", preparedPassword: "pencil", clientNonce: vector.clientNonce)
        #expect(throws: SCRAMConversation.Failure.serverSignatureMismatch) { try fresh.verifyServerFinal(vector.serverFinal) }
    }

    @Test("A server nonce that doesn't extend the client's, too few iterations, or a garbled message is refused")
    func badServerFirst() {
        var conversation = SCRAMConversation(variant: .sha256, username: "user", preparedPassword: "pencil", clientNonce: "abc")
        #expect(throws: SCRAMConversation.Failure.nonceMismatch) { try conversation.clientFinalMessage(serverFirst: "r=xyz123,s=c2FsdA==,i=4096") }
        #expect(throws: SCRAMConversation.Failure.nonceMismatch) { try conversation.clientFinalMessage(serverFirst: "r=abc,s=c2FsdA==,i=4096") }
        #expect(throws: SCRAMConversation.Failure.tooFewIterations(4095)) { try conversation.clientFinalMessage(serverFirst: "r=abcdef,s=c2FsdA==,i=4095") }
        #expect(throws: SCRAMConversation.Failure.self) { try conversation.clientFinalMessage(serverFirst: "r=abcdef,s=!!!,i=4096") }
        #expect(throws: SCRAMConversation.Failure.self) { try conversation.clientFinalMessage(serverFirst: "r=abcdef,i=4096") }
        #expect(throws: SCRAMConversation.Failure.self) { try conversation.clientFinalMessage(serverFirst: "m=ext,r=abcdef,s=c2FsdA==,i=4096") }
        #expect(throws: SCRAMConversation.Failure.self) { try conversation.clientFinalMessage(serverFirst: "garbage") }
    }

    @Test("Random nonces are long, distinct and comma-free")
    func nonces() {
        let nonces = (0..<50).map { _ in SCRAMConversation.randomNonce() }
        #expect(Set(nonces).count == 50)
        #expect(nonces.allSatisfy { $0.count >= 32 && !$0.contains(",") })
    }

    @Test("A cached salted password gives the same proof as computing it again")
    func saltCache() throws {
        let cache = SaltedPasswordCache()
        let vector = Self.vectors[1]
        for _ in 0..<2 {
            var conversation = SCRAMConversation(variant: .sha256, username: "user", preparedPassword: "pencil", clientNonce: vector.clientNonce, cache: cache)
            #expect(try conversation.clientFinalMessage(serverFirst: vector.serverFirst) == vector.clientFinal)
        }
    }
}

/// SASLprep (RFC 4013), with the RFC's own examples and the MongoDB auth spec's.
@Suite("SASLprep")
struct SASLprepTests {
    @Test("RFC 4013's examples: soft hyphen removed, case kept, compatibility forms folded")
    func rfcExamples() throws {
        #expect(try SASLprep.prepare("I\u{00AD}X") == "IX")
        #expect(try SASLprep.prepare("user") == "user")
        #expect(try SASLprep.prepare("USER") == "USER")
        #expect(try SASLprep.prepare("\u{00AA}") == "a")
        #expect(try SASLprep.prepare("\u{2168}") == "IX")
        #expect(throws: SASLprep.Failure.prohibited("\u{0007}")) { try SASLprep.prepare("\u{0007}") }
        #expect(throws: SASLprep.Failure.bidirectional) { try SASLprep.prepare("\u{0627}\u{0031}") }
    }

    @Test("Non-ASCII spaces become spaces; zero-width characters disappear; NFKC composes")
    func mapping() throws {
        #expect(try SASLprep.prepare("a\u{00A0}b\u{3000}c") == "a b c")
        #expect(try SASLprep.prepare("a\u{200B}b\u{FEFF}c") == "abc")
        #expect(try SASLprep.prepare("e\u{0301}") == "\u{00E9}")
        #expect(try SASLprep.prepare("\u{FB01}") == "fi")
    }

    @Test("Control, private-use, non-character, tagging and display-changing characters are refused")
    func prohibited() {
        let values: [UInt32] = [0x0000, 0x001F, 0x0085, 0xE000, 0xF0000, 0xFDD0, 0xFFFE, 0x1FFFF, 0xE0041, 0x200E, 0x2FF0, 0xFFFD]
        for scalar in values.compactMap(Unicode.Scalar.init) {
            #expect(throws: SASLprep.Failure.prohibited(scalar)) { try SASLprep.prepare("a" + String(scalar)) }
        }
    }

    @Test("Code points Unicode 3.2 hadn't assigned are refused: catches a password that preps differently on the server")
    func unassigned() {
        // U+0221 arrived in Unicode 4.0, and U+1F600 (😀) in 6.1.
        #expect(throws: SASLprep.Failure.unassigned("\u{0221}")) { try SASLprep.prepare("\u{0221}") }
        #expect(throws: SASLprep.Failure.unassigned("\u{1F600}")) { try SASLprep.prepare("pass\u{1F600}") }
    }

    @Test("Right-to-left text passes alone and must start and end right-to-left; mixed with left-to-right letters it's refused")
    func bidirectional() throws {
        #expect(try SASLprep.prepare("\u{05D0}\u{05D1}") == "\u{05D0}\u{05D1}")
        #expect(try SASLprep.prepare("\u{0627}1\u{0628}") == "\u{0627}1\u{0628}")
        #expect(throws: SASLprep.Failure.bidirectional) { try SASLprep.prepare("\u{05D0}a\u{05D1}") }
        #expect(throws: SASLprep.Failure.bidirectional) { try SASLprep.prepare("1\u{05D0}") }
    }
}
