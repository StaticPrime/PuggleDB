import CryptoKit
import Foundation
import Testing
@testable import PuggleDBKit

/// The test-only keys in Fixtures/SSHKeys, made for these tests with common key tools. They protect nothing.
enum SSHFixtures {
    static let passphrase = "puggle test passphrase"

    static func data(_ name: String) throws -> Data {
        guard let url = Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures/SSHKeys") else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: name])
        }
        return try Data(contentsOf: url)
    }

    /// The key blob in `name.pub` (`type base64 comment`).
    static func publicBlob(_ name: String) throws -> [UInt8] {
        let text = String(decoding: try data(name + ".pub"), as: UTF8.self)
        let parts = text.split(whereSeparator: \.isWhitespace)
        guard parts.count >= 2, let blob = Data(base64Encoded: String(parts[1])) else { throw CocoaError(.fileReadCorruptFile) }
        return Array(blob)
    }

    static func key(_ name: String, passphrase: String? = nil) throws -> SSHPrivateKey {
        try SSHKeyFile.privateKey(from: try data(name), passphrase: passphrase)
    }
}

@Suite("SSH: private key files")
struct SSHKeyFileTests {
    struct KeyCase: Sendable, CustomTestStringConvertible {
        var file: String
        var encrypted: Bool
        var keyType: String
        var testDescription: String { file }
    }

    static let keys: [KeyCase] = [
        // openssh-key-v1, unencrypted and protected with bcrypt and each cipher.
        KeyCase(file: "ed25519", encrypted: false, keyType: "ssh-ed25519"),
        KeyCase(file: "ecdsa-p256", encrypted: false, keyType: "ecdsa-sha2-nistp256"),
        KeyCase(file: "ecdsa-p384", encrypted: false, keyType: "ecdsa-sha2-nistp384"),
        KeyCase(file: "ecdsa-p521", encrypted: false, keyType: "ecdsa-sha2-nistp521"),
        KeyCase(file: "rsa-3072", encrypted: false, keyType: "ssh-rsa"),
        KeyCase(file: "ed25519-encrypted", encrypted: true, keyType: "ssh-ed25519"),
        KeyCase(file: "ecdsa-p256-encrypted", encrypted: true, keyType: "ecdsa-sha2-nistp256"),
        KeyCase(file: "ecdsa-p521-encrypted", encrypted: true, keyType: "ecdsa-sha2-nistp521"),
        KeyCase(file: "rsa-2048-encrypted", encrypted: true, keyType: "ssh-rsa"),
        KeyCase(file: "ed25519-encrypted-aes256-cbc", encrypted: true, keyType: "ssh-ed25519"),
        KeyCase(file: "ed25519-encrypted-aes128-ctr", encrypted: true, keyType: "ssh-ed25519"),
        KeyCase(file: "ed25519-encrypted-aes256-gcm", encrypted: true, keyType: "ssh-ed25519"),
        KeyCase(file: "ed25519-encrypted-chacha20-poly1305", encrypted: true, keyType: "ssh-ed25519"),
        // PEM: PKCS #1 RSA and SEC1 EC, plain and with legacy DEK-Info encryption (AES-128-CBC and DES-EDE3-CBC).
        KeyCase(file: "rsa-2048-pkcs1", encrypted: false, keyType: "ssh-rsa"),
        KeyCase(file: "rsa-2048-pkcs1-encrypted", encrypted: true, keyType: "ssh-rsa"),
        KeyCase(file: "rsa-2048-pkcs1-encrypted-des3", encrypted: true, keyType: "ssh-rsa"),
        KeyCase(file: "ecdsa-p256-sec1", encrypted: false, keyType: "ecdsa-sha2-nistp256"),
        KeyCase(file: "ecdsa-p384-sec1-encrypted", encrypted: true, keyType: "ecdsa-sha2-nistp384"),
        KeyCase(file: "ecdsa-p521-sec1", encrypted: false, keyType: "ecdsa-sha2-nistp521"),
        // PKCS #8, plain and PBES2-encrypted (PBKDF2 with HMAC-SHA-1, -256 and -512; AES-128 and AES-256).
        KeyCase(file: "rsa-2048-pkcs8", encrypted: false, keyType: "ssh-rsa"),
        KeyCase(file: "ecdsa-p256-pkcs8", encrypted: false, keyType: "ecdsa-sha2-nistp256"),
        KeyCase(file: "ecdsa-p384-pkcs8-named", encrypted: false, keyType: "ecdsa-sha2-nistp384"),
        KeyCase(file: "ed25519-pkcs8", encrypted: false, keyType: "ssh-ed25519"),
        KeyCase(file: "ecdsa-p521-pkcs8-encrypted", encrypted: true, keyType: "ecdsa-sha2-nistp521"),
        KeyCase(file: "ed25519-pkcs8-encrypted", encrypted: true, keyType: "ssh-ed25519"),
        KeyCase(file: "rsa-2048-pkcs8-encrypted", encrypted: true, keyType: "ssh-rsa"),
    ]

    @Test("Every format reads to the key its .pub file holds, and signs what the public key verifies: catches a misread field",
          arguments: keys)
    func reads(_ testCase: KeyCase) throws {
        let key = try SSHFixtures.key(testCase.file, passphrase: testCase.encrypted ? SSHFixtures.passphrase : nil)
        #expect(key.publicKey.keyType == testCase.keyType)
        #expect(key.publicKey.blob == (try SSHFixtures.publicBlob(testCase.file)))
        #expect(SSHKeyFile.isEncrypted(try SSHFixtures.data(testCase.file)) == testCase.encrypted)
        let data = Array("session id and sign-in request".utf8)
        for algorithm in key.publicKey.signatureAlgorithms {
            let signature = try key.signatureBlob(for: data, algorithm: algorithm)
            #expect(key.publicKey.isValidSignature(signature, for: data, algorithm: algorithm))
            #expect(!key.publicKey.isValidSignature(signature, for: data + [0], algorithm: algorithm))
        }
    }

    @Test("A wrong passphrase is told apart from a damaged file, in every encrypted format: catches \"damaged\" for a typo",
          arguments: keys.filter(\.encrypted))
    func wrongPassphrase(_ testCase: KeyCase) throws {
        #expect(throws: SSHKeyFileError.wrongPassphrase) { _ = try SSHFixtures.key(testCase.file, passphrase: "not the passphrase") }
        #expect(throws: SSHKeyFileError.passphraseRequired) { _ = try SSHFixtures.key(testCase.file, passphrase: nil) }
        #expect(throws: SSHKeyFileError.passphraseRequired) { _ = try SSHFixtures.key(testCase.file, passphrase: "") }
    }

    @Test("Keys PuggleDB can't sign with are refused by name: DSA, X25519, and RSA under 2048 bits")
    func unsupportedKeys() throws {
        #expect(throws: SSHKeyFileError.unsupportedKeyType("DSA")) { _ = try SSHFixtures.key("dsa-pkcs8") }
        #expect(throws: SSHKeyFileError.unsupportedKeyType("X25519 (a key-agreement key, which can’t sign)")) { _ = try SSHFixtures.key("x25519-pkcs8") }
        #expect(throws: SSHKeyFileError.weakKey(bits: 1024)) { _ = try SSHFixtures.key("rsa-1024-pkcs1") }
        #expect(SSHKeyFileError.weakKey(bits: 1024).message.contains("2048 bits or more"))
    }

    @Test("A public key file, an empty file and text that isn't a key each say what they are")
    func notPrivateKeys() throws {
        #expect(throws: SSHKeyFileError.publicKey) { _ = try SSHFixtures.key("ed25519.pub") }
        #expect(throws: SSHKeyFileError.publicKey) { _ = try SSHKeyFile.privateKey(from: Data("---- BEGIN SSH2 PUBLIC KEY ----\nComment: x\nAAAA\n---- END SSH2 PUBLIC KEY ----\n".utf8), passphrase: nil) }
        #expect(throws: SSHKeyFileError.unrecognizedFormat) { _ = try SSHKeyFile.privateKey(from: Data(), passphrase: nil) }
        #expect(throws: SSHKeyFileError.unrecognizedFormat) { _ = try SSHKeyFile.privateKey(from: Data("hello".utf8), passphrase: nil) }
        #expect(throws: SSHKeyFileError.unrecognizedFormat) { _ = try SSHKeyFile.privateKey(from: Data([0xFF, 0xFE, 0x00]), passphrase: nil) }
        #expect(SSHKeyFile.isEncrypted(Data("hello".utf8)) == nil)
    }

    @Test("Damaged files are refused without crashing: truncated base64, a cut-off body, a flipped byte")
    func damaged() throws {
        let text = String(decoding: try SSHFixtures.data("ed25519"), as: UTF8.self)
        var lines = text.split(separator: "\n").map(String.init)
        // Drop a middle line of base64: the structure ends early.
        lines.remove(at: 2)
        let truncated = Data(lines.joined(separator: "\n").utf8)
        #expect(throws: SSHKeyFileError.self) { _ = try SSHKeyFile.privateKey(from: truncated, passphrase: nil) }
        #expect(throws: SSHKeyFileError.damaged("its base64 text is damaged")) {
            _ = try SSHKeyFile.privateKey(from: Data("-----BEGIN OPENSSH PRIVATE KEY-----\nb3Blb!!!\n-----END OPENSSH PRIVATE KEY-----\n".utf8), passphrase: nil)
        }
        #expect(throws: SSHKeyFileError.damaged("its OPENSSH PRIVATE KEY block has no END line")) {
            _ = try SSHKeyFile.privateKey(from: Data("-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaA==\n".utf8), passphrase: nil)
        }
        // Every single-byte change to an unencrypted key's body is caught by the structure or the half check.
        let block = try #require(try SSHKeyFile.pemBlocks(try SSHFixtures.data("ecdsa-p256")).first)
        for index in stride(from: 0, to: block.body.count, by: 7) {
            var body = block.body
            body[index] ^= 0x41
            do {
                let key = try SSHKeyFile.openSSHKey(body, passphrase: nil)
                // A change in the comment leaves the key intact.
                #expect(key.publicKey.blob == (try SSHFixtures.publicBlob("ecdsa-p256")))
            } catch {
                #expect((error as? SSHKeyFileError) != .wrongPassphrase)
            }
        }
    }

    @Test("Encrypted openssh-key-v1 keys whose tag fails read as a wrong passphrase, even with the right one: catches skipping the tag")
    func tamperedAEADKey() throws {
        let block = try #require(try SSHKeyFile.pemBlocks(try SSHFixtures.data("ed25519-encrypted-aes256-gcm")).first)
        var body = block.body
        body[body.count - 20] ^= 1
        #expect(throws: SSHKeyFileError.wrongPassphrase) { _ = try SSHKeyFile.openSSHKey(body, passphrase: Array(SSHFixtures.passphrase.utf8)) }
    }

    @Test("Printing or dumping a credential or a private key never shows the password or the key's numbers")
    func redaction() throws {
        let rsa = try SSHFixtures.key("rsa-2048-pkcs1")
        let password = SSHCredential.password("zebra-quartz-secret")
        var dumped = ""
        dump(password, to: &dumped)
        dump(SSHCredential.privateKey(rsa), to: &dumped)
        dump(rsa, to: &dumped)
        guard case .rsa(let material) = rsa.material else { Issue.record("Not an RSA key"); return }
        dump(material, to: &dumped)
        let printed = [String(describing: password), String(reflecting: password), String(describing: rsa), String(describing: material), dumped]
        let modulusHex = material.modulus.prefix(8).map { String(format: "%02x", $0) }.joined()
        for text in printed {
            #expect(!text.contains("zebra"))
            #expect(!text.lowercased().contains(modulusHex))
        }
        #expect(String(describing: rsa) == "SSHPrivateKey(RSA 2048-bit)")
    }

    @Test("The editor's key check gives the type and fingerprint, or the sentence that says what's wrong")
    func keyInfo() throws {
        let info = try SSHPrivateKeyInfo(keyFile: try SSHFixtures.data("rsa-2048-encrypted"), passphrase: SSHFixtures.passphrase)
        #expect(info.keyType == "ssh-rsa")
        #expect(info.typeDescription == "RSA 2048-bit")
        #expect(info.fingerprint == SSHHostKey(algorithm: "ssh-rsa", data: Data(try SSHFixtures.publicBlob("rsa-2048-encrypted"))).fingerprint)
        #expect(SSHPrivateKeyInfo.needsPassphrase(try SSHFixtures.data("rsa-2048-encrypted")) == true)
        #expect(SSHPrivateKeyInfo.needsPassphrase(try SSHFixtures.data("ed25519")) == false)
        #expect(SSHPrivateKeyInfo.needsPassphrase(Data("not a key".utf8)) == nil)
        #expect(throws: DatabaseError.configuration(message: "The SSH private key’s passphrase is wrong.")) {
            _ = try SSHPrivateKeyInfo(keyFile: try SSHFixtures.data("ed25519-encrypted"), passphrase: "nope")
        }
        #expect(throws: DatabaseError.configuration(message: "PuggleDB can’t sign in with a DSA key. Use an Ed25519, ECDSA or RSA key.")) {
            _ = try SSHPrivateKeyInfo(keyFile: try SSHFixtures.data("dsa-pkcs8"), passphrase: nil)
        }
    }

    @Test("Explicit curve parameters are recognized only when every one matches the named curve")
    func explicitCurves() throws {
        let fixture = try #require(try SSHKeyFile.pemBlocks(try SSHFixtures.data("ecdsa-p256-pkcs8")).first)
        let outer = try DERReader.single(fixture.body).children()
        let algorithm = try outer[1].children()
        #expect(try NamedCurve(explicitParameters: algorithm[1]) == .p256)
        // Change b: no longer P-256.
        var tampered = algorithm[1]
        let index = try #require(tampered.contents.firstIndex(of: 0x5A))
        tampered.contents[index] = 0x5B
        #expect(throws: SSHWireError.self) { _ = try NamedCurve(explicitParameters: tampered) }
    }
}

/// Signature checks against signatures made by an independent implementation.
@Suite("SSH: signature verification")
struct SSHSignatureTests {
    static let message = Array("PuggleDB signature test".utf8)

    static func blob(_ algorithm: String, _ signature: [UInt8]) -> [UInt8] {
        var writer = SSHWriter()
        writer.writeText(algorithm)
        writer.writeString(signature)
        return writer.bytes
    }

    @Test("An Ed25519 signature made elsewhere verifies, and a changed one doesn't")
    func ed25519() throws {
        let key = try SSHPublicKey(blob: try SSHFixtures.publicBlob("ed25519-pkcs8"))
        let signature = hexBytes("5bb03a21fc7245d21a03e201899e175b170333d4d2295c5c76380f8d51cae161f8a4f5bb9ea2dd44e1f70a7c51f88a1a3ff61e1441af23497624db0feee4ed04")
        #expect(key.isValidSignature(Self.blob("ssh-ed25519", signature), for: Self.message, algorithm: "ssh-ed25519"))
        var changed = signature
        changed[10] ^= 1
        #expect(!key.isValidSignature(Self.blob("ssh-ed25519", changed), for: Self.message, algorithm: "ssh-ed25519"))
        #expect(!key.isValidSignature(Self.blob("ssh-ed25519", Array(signature.dropLast())), for: Self.message, algorithm: "ssh-ed25519"))
    }

    @Test("An ECDSA P-384 signature made elsewhere verifies once its DER r and s become SSH mpints")
    func ecdsa() throws {
        let key = try SSHPublicKey(blob: try SSHFixtures.publicBlob("ecdsa-p384-pkcs8-named"))
        let der = hexBytes("306502301559d99135e417d5cb3858bbf0a3cfb4c121523572645df09921a8df8b00627bf5f977d6f827622619cbb5dbadcad7f1023100f37dc7d7c0c96edbe05bf704504155cd1617ce561887d39ac6afdd7f06087df40a9d92664fae9270a89646de6b5d2787")
        let parts = try DERReader.single(der).children()
        var inner = SSHWriter()
        inner.writePositiveMPInt(try parts[0].positiveInteger())
        inner.writePositiveMPInt(try parts[1].positiveInteger())
        #expect(key.isValidSignature(Self.blob("ecdsa-sha2-nistp384", inner.bytes), for: Self.message, algorithm: "ecdsa-sha2-nistp384"))
        #expect(!key.isValidSignature(Self.blob("ecdsa-sha2-nistp384", inner.bytes), for: Self.message + [1], algorithm: "ecdsa-sha2-nistp384"))
        // r and s out of range, or trailing data, are refused rather than truncated.
        #expect(SSHPublicKey.ecdsaRawSignature(inner.bytes + [0], curve: .p384) == nil)
        var huge = SSHWriter()
        huge.writePositiveMPInt([UInt8](repeating: 0x7F, count: 49))
        huge.writePositiveMPInt([1])
        #expect(SSHPublicKey.ecdsaRawSignature(huge.bytes, curve: .p384) == nil)
    }

    @Test("RSA signatures made elsewhere verify with SHA-512 and SHA-256, each only under its own name, and ssh-rsa is refused")
    func rsa() throws {
        let key = try SSHPublicKey(blob: try SSHFixtures.publicBlob("rsa-2048-pkcs8"))
        let sha512 = hexBytes("597a7859f23c56e6a5a90f642a9bb23aaac3aa8dcadbb1027e2479385b77f3cb5b4a92b8cbf2256313e3f1b5834ddcc1c97286ade11d9d4caf4ecb1d887fa1443ac644c98cd6dca117dd7a6d35f740f3b40f3670e9ac4f9ab2b15ae924523600d920a7537bf352046d322254a98c3419cab286e3c6d25c9eba133475c132df6ab9f2e3e13f0c291b667100d46fe1a319c6c1fb55b2a844bd18d1fbda8a96777b072e80f4b022b2aa7c669fad151fdb2e91f1ffb8b65542c29783058f9e67fc3c0bc04632d51cb3b0b0e5e753277881f7a8bade33a8809de4074fab9eac1792e2189d6091cfc7756eddc4acd46791baab9c704c5a529ee62a8076022b838da386")
        let sha256 = hexBytes("5a303a13b4d84211dc2d8f77d1bb361c08a637912634d8b7bef80b831c22226608005ee6d1164eff94714ef22c447a7b2bc5baacac89d669c8fcac338ee7b5537bd1fdddaede2b8caa481a5d53eb8daaf697a0cdaf13373a6f1379efd5a1c8d5fa49eefc42360876168855e58742b32af0a50e8a629dff916598cf57f3d69acf09136c2ae069f5e80a2655d60fd55cf9ee1e1b68cdf9fe446410b4d07024bfc1262b704c4f616aa713d9509b2f9992305909545bc539484d39693b8c31dac85f5a18ba07e9acd202840da73bdb870d9a5066dfe30023c8b1b455d6158d815be370f5ee90bf9be1a868f52f08650625549c041fd08d15bb9c6eec5e8be8bd1ee4")
        #expect(key.isValidSignature(Self.blob("rsa-sha2-512", sha512), for: Self.message, algorithm: "rsa-sha2-512"))
        #expect(key.isValidSignature(Self.blob("rsa-sha2-256", sha256), for: Self.message, algorithm: "rsa-sha2-256"))
        // The blob's name must be the algorithm the exchange agreed on.
        #expect(!key.isValidSignature(Self.blob("rsa-sha2-256", sha512), for: Self.message, algorithm: "rsa-sha2-512"))
        #expect(!key.isValidSignature(Self.blob("rsa-sha2-512", sha512), for: Self.message, algorithm: "rsa-sha2-256"))
        // SHA-1 signatures are never checked, whatever the server calls them.
        #expect(!key.isValidSignature(Self.blob("ssh-rsa", sha512), for: Self.message, algorithm: "ssh-rsa"))
        #expect(!key.signatureAlgorithms.contains("ssh-rsa"))
    }

    @Test("Key blobs with trailing bytes, a mismatched curve name or a short RSA modulus are refused")
    func malformedBlobs() throws {
        let ed25519 = try SSHFixtures.publicBlob("ed25519")
        #expect(throws: SSHKeyError.self) { _ = try SSHPublicKey(blob: ed25519 + [0]) }
        var mismatched = SSHWriter()
        mismatched.writeText("ecdsa-sha2-nistp256")
        mismatched.writeText("nistp384")
        mismatched.writeString(Array(try SSHFixtures.publicBlob("ecdsa-p384").suffix(97)))
        #expect(throws: SSHKeyError.self) { _ = try SSHPublicKey(blob: mismatched.bytes) }
        var weak = SSHWriter()
        weak.writeText("ssh-rsa")
        weak.writePositiveMPInt([1, 0, 1])
        weak.writePositiveMPInt([UInt8](repeating: 0xC3, count: 128))
        #expect(throws: SSHKeyError.weakRSA(bits: 1024)) { _ = try SSHPublicKey(blob: weak.bytes) }
        #expect(SSHHostKey(algorithm: "rsa-sha2-512", data: Data(try SSHFixtures.publicBlob("rsa-3072"))).typeDescription == "RSA 3072-bit")
        #expect(SSHHostKey(algorithm: "rsa-sha2-512", data: Data(try SSHFixtures.publicBlob("rsa-3072"))).keyType == "ssh-rsa")
        #expect(SSHHostKey(algorithm: "ssh-ed25519", data: Data(ed25519)).typeDescription == "Ed25519")
    }
}
