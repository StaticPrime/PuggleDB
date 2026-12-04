import CryptoKit
import Foundation
import Testing
@testable import PuggleDBKit

/// The Ed25519 signatures MariaDB’s ed25519 and parsec sign-ins make.
@Suite("MariaDB Ed25519")
struct MariaDBEd25519Tests {
    /// RFC 8032’s first three test vectors: seed, public key, message, signature.
    static let vectors: [(seed: String, publicKey: String, message: String, signature: String)] = [
        ("9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60", "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a", "",
         "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b"),
        ("4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb", "3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c", "72",
         "92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00"),
        ("c5aa8df43f9f837bedb7442f31dcb7b166d38535076f094b85ce3a2e0b4458f7", "fc51cd8e6218a1a38da47ed00230f0580816ed13ba3303ac5deb911548908025", "af82",
         "6291d657deec24024827e69c3abe01a30ce548a284743a445e3680d7db5ac3ac18ff9b538d16f290ae67f760984dc6594a7c15e9716ed28dc027beceea1ec40a"),
    ]

    @Test("A seed’s public key and signatures are RFC 8032’s own: catches field, point or scalar arithmetic that is off")
    func rfc8032Vectors() {
        for vector in Self.vectors {
            let signed = MariaDBEd25519.sign(mariaDBBytes(vector.message), seed: mariaDBBytes(vector.seed))
            #expect(signed.publicKey == mariaDBBytes(vector.publicKey), "\(vector.publicKey)")
            #expect(signed.signature == mariaDBBytes(vector.signature), "\(vector.publicKey)")
            #expect(MariaDBEd25519.publicKey(seed: mariaDBBytes(vector.seed)) == mariaDBBytes(vector.publicKey))
        }
    }

    @Test("Seeds agree with the system’s Ed25519 on keys and signatures, for many messages: catches arithmetic that fails only for some values")
    func agreesWithSystemSigning() throws {
        var generator = SystemRandomNumberGenerator()
        for round in 0..<8 {
            let seed = (0..<32).map { _ in UInt8.random(in: 0...255, using: &generator) }
            let message = (0..<(round * 7)).map { _ in UInt8.random(in: 0...255, using: &generator) }
            let key = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
            let signed = MariaDBEd25519.sign(message, seed: seed)
            #expect(signed.publicKey == Array(key.publicKey.rawRepresentation), "round \(round)")
            #expect(key.publicKey.isValidSignature(Data(signed.signature), for: Data(message)), "round \(round)")
        }
    }

    @Test("A password’s key (SHA-512 of the whole password) signs what the system’s Ed25519 accepts, for empty, long and non-ASCII passwords and a nonce ending in a zero byte: catches the password cut or hashed another way")
    func passwordSignatures() throws {
        var nonce = Array(repeating: UInt8(0xA5), count: 31)
        nonce.append(0)
        for password in ["", "secret", "pässwörd 🐶", String(repeating: "long password ", count: 40)] {
            let signed = MariaDBEd25519.sign(nonce, password: password)
            #expect(signed.publicKey == MariaDBEd25519.publicKey(password: password))
            let key = try Curve25519.Signing.PublicKey(rawRepresentation: signed.publicKey)
            #expect(key.isValidSignature(Data(signed.signature), for: Data(nonce)), "\(password.prefix(12))")
            #expect(!key.isValidSignature(Data(signed.signature), for: Data(nonce.dropLast())), "the zero byte is signed too")
        }
        #expect(MariaDBEd25519.publicKey(password: "secret") != MariaDBEd25519.publicKey(password: "secret "))
    }
}
