import CommonCrypto
import CryptoKit
import Foundation

/// Why an SSH private key file can't be used. Each sentence says what to do; none quotes the key or the passphrase.
enum SSHKeyFileError: Error, Hashable, Sendable {
    case unrecognizedFormat
    /// The file holds a public key, not the private one.
    case publicKey
    case passphraseRequired
    case wrongPassphrase
    /// "DSA", "Ed448", "security key (sk-ssh-ed25519@openssh.com)"…
    case unsupportedKeyType(String)
    /// The cipher or key derivation that protects the key.
    case unsupportedEncryption(String)
    case damaged(String)
    case weakKey(bits: Int)
    case tooManyKeys(Int)

    var message: String {
        switch self {
        case .unrecognizedFormat:
            "The SSH private key couldn’t be read: it isn’t a private key in a format PuggleDB reads (BEGIN OPENSSH PRIVATE KEY, BEGIN RSA PRIVATE KEY, BEGIN EC PRIVATE KEY or BEGIN PRIVATE KEY)."
        case .publicKey:
            "The file chosen as the SSH private key holds a public key. Choose the private key instead (usually the file without .pub)."
        case .passphraseRequired:
            "The SSH private key is protected by a passphrase. Enter the passphrase with the key."
        case .wrongPassphrase:
            "The SSH private key’s passphrase is wrong."
        case .unsupportedKeyType(let type):
            "PuggleDB can’t sign in with a \(type) key. Use an Ed25519, ECDSA or RSA key."
        case .unsupportedEncryption(let name):
            "The SSH private key is protected with \(name), which PuggleDB can’t open. Save it again with a current tool, or without a passphrase."
        case .damaged(let detail):
            "The SSH private key is damaged: \(detail)."
        case .weakKey(let bits):
            "The SSH private key is a \(bits)-bit RSA key, which is too weak to use. Use an RSA key of \(SSHPublicKey.minimumRSABits) bits or more, or an Ed25519 key."
        case .tooManyKeys(let count):
            "The SSH private key file holds \(count) keys; PuggleDB reads files that hold one."
        }
    }
}

/// Reads SSH private key files: `openssh-key-v1` (-----BEGIN OPENSSH PRIVATE KEY-----, unencrypted or protected with bcrypt and AES,
/// 3DES or ChaCha20-Poly1305), PEM PKCS #1 RSA and SEC1 EC keys (unencrypted, or with the legacy `DEK-Info`
/// encryption), and PKCS #8 (unencrypted, or encrypted with PBES2: PBKDF2 and AES-CBC or 3DES-CBC).
enum SSHKeyFile {
    /// Files larger than this aren't key files.
    static let maximumSize = 1 << 20
    /// The most bcrypt rounds a key file may ask for: far above what any tool uses, low enough not to hang.
    static let maximumBcryptRounds: UInt32 = 10_000
    /// The most PBKDF2 iterations a PKCS #8 file may ask for.
    static let maximumPBKDF2Iterations = 10_000_000

    /// The key in `data`, opened with `passphrase` when it's encrypted.
    static func privateKey(from data: Data, passphrase: String?) throws(SSHKeyFileError) -> SSHPrivateKey {
        let blocks = try pemBlocks(data)
        let passphraseBytes = passphrase.map { Array($0.utf8) }
        for block in blocks {
            switch block.label {
            case "OPENSSH PRIVATE KEY":
                return try openSSHKey(block.body, passphrase: passphraseBytes)
            case "RSA PRIVATE KEY":
                let der = try decryptLegacyPEM(block, passphrase: passphraseBytes)
                return try withWrongPassphraseWhenEncrypted(block) { () throws(SSHKeyFileError) in try pkcs1Key(der) }
            case "EC PRIVATE KEY":
                let der = try decryptLegacyPEM(block, passphrase: passphraseBytes)
                return try withWrongPassphraseWhenEncrypted(block) { () throws(SSHKeyFileError) in try sec1Key(der, curve: nil) }
            case "PRIVATE KEY":
                return try pkcs8Key(block.body)
            case "ENCRYPTED PRIVATE KEY":
                let der = try decryptPKCS8(block.body, passphrase: passphraseBytes)
                do {
                    return try pkcs8Key(der)
                } catch .damaged {
                    throw .wrongPassphrase
                }
            case "DSA PRIVATE KEY":
                throw .unsupportedKeyType("DSA")
            default:
                continue
            }
        }
        if blocks.contains(where: { $0.label.hasSuffix("PUBLIC KEY") }) { throw .publicKey }
        throw .unrecognizedFormat
    }

    /// Whether the key in `data` needs a passphrase, or nil when it isn't a key file PuggleDB reads.
    static func isEncrypted(_ data: Data) -> Bool? {
        guard let blocks = try? pemBlocks(data) else { return nil }
        for block in blocks {
            switch block.label {
            case "OPENSSH PRIVATE KEY":
                var reader = SSHReader(block.body, offset: openSSHMagic.count)
                guard block.body.starts(with: openSSHMagic), let cipher = try? reader.readText() else { return nil }
                return cipher != "none"
            case "RSA PRIVATE KEY", "EC PRIVATE KEY":
                return block.headers["Proc-Type"]?.contains("ENCRYPTED") == true
            case "PRIVATE KEY":
                return false
            case "ENCRYPTED PRIVATE KEY":
                return true
            default:
                continue
            }
        }
        return nil
    }

    // MARK: PEM

    struct PEMBlock {
        var label: String
        var headers: [String: String]
        var body: [UInt8]
    }

    /// Every `-----BEGIN …-----` block, in order. A public key on one line (`ssh-ed25519 AAAA…`) is reported as one.
    static func pemBlocks(_ data: Data) throws(SSHKeyFileError) -> [PEMBlock] {
        guard data.count <= maximumSize, let text = String(data: data, encoding: .utf8) else { throw .unrecognizedFormat }
        let lines = text.split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r\n" || $0 == "\r" }
            .map { $0.trimmingCharacters(in: .whitespaces) }
        if let first = lines.first(where: { !$0.isEmpty }), isOneLinePublicKey(first) {
            return [PEMBlock(label: "SSH PUBLIC KEY", headers: [:], body: [])]
        }
        var blocks: [PEMBlock] = []
        var index = 0
        while index < lines.count {
            let line = lines[index]
            index += 1
            guard let label = Self.label(line, marker: "BEGIN") else { continue }
            var headers: [String: String] = [:]
            var base64 = ""
            var closed = false
            var inHeaders = true
            while index < lines.count {
                let content = lines[index]
                index += 1
                if Self.label(content, marker: "END") == label {
                    closed = true
                    break
                }
                if inHeaders, let colon = content.firstIndex(of: ":") {
                    headers[String(content[..<colon]).trimmingCharacters(in: .whitespaces)] =
                        String(content[content.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                    continue
                }
                inHeaders = false
                base64 += content
            }
            guard closed else { throw .damaged("its \(label) block has no END line") }
            if label.hasSuffix("PUBLIC KEY") || label == "SSH2 PUBLIC KEY" {
                blocks.append(PEMBlock(label: label, headers: headers, body: []))
                continue
            }
            guard let body = Data(base64Encoded: base64) else { throw .damaged("its base64 text is damaged") }
            blocks.append(PEMBlock(label: label, headers: headers, body: Array(body)))
        }
        return blocks
    }

    /// "RSA PRIVATE KEY" from "-----BEGIN RSA PRIVATE KEY-----" (or the four-dash "---- BEGIN SSH2 PUBLIC KEY ----").
    private static func label(_ line: String, marker: String) -> String? {
        for dashes in ["-----", "---- "] {
            let prefix = dashes + marker + " "
            let suffix = dashes == "-----" ? "-----" : " ----"
            if line.hasPrefix(prefix), line.hasSuffix(suffix), line.count > prefix.count + suffix.count {
                return String(line.dropFirst(prefix.count).dropLast(suffix.count))
            }
        }
        return nil
    }

    private static func isOneLinePublicKey(_ line: String) -> Bool {
        let parts = line.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2 else { return false }
        let type = parts[0]
        let known = type == "ssh-ed25519" || type == "ssh-rsa" || type == "ssh-dss" || type.hasPrefix("ecdsa-sha2-") || type.hasPrefix("sk-")
        return known && parts[1].hasPrefix("AAAA")
    }

    // MARK: openssh-key-v1

    private static let openSSHMagic = Array("openssh-key-v1\0".utf8)

    /// `openssh-key-v1`: the magic, the cipher, the KDF and its options, one public key, then the private section,
    /// encrypted when the cipher isn't "none" (followed by the tag for AEAD ciphers).
    static func openSSHKey(_ data: [UInt8], passphrase: [UInt8]?) throws(SSHKeyFileError) -> SSHPrivateKey {
        guard data.starts(with: openSSHMagic) else { throw .damaged("it doesn’t start with openssh-key-v1") }
        var reader = SSHReader(data, offset: openSSHMagic.count)
        do {
            let cipherName = try reader.readText()
            let kdfName = try reader.readText()
            let kdfOptions = try reader.readString()
            let count = try reader.readUInt32()
            guard count == 1 else { throw SSHKeyFileError.tooManyKeys(Int(count)) }
            let publicBlob = try reader.readString()
            var publicReader = SSHReader(publicBlob)
            try checkSupported(keyType: try publicReader.readText())
            guard let cipher = KeyFileCipher(name: cipherName) else { throw SSHKeyFileError.unsupportedEncryption("the \(cipherName) cipher") }
            let encrypted = try reader.readString()
            let tag = try reader.readBytes(cipher.tagSize)
            try reader.expectEnd()
            guard encrypted.count >= cipher.blockSize, encrypted.count % cipher.blockSize == 0 else {
                throw SSHKeyFileError.damaged("its private section isn’t a whole number of blocks")
            }

            let section: [UInt8]
            if cipher.isNone {
                guard kdfName == "none", kdfOptions.isEmpty else { throw SSHKeyFileError.damaged("it names a key derivation but no cipher") }
                section = encrypted
            } else {
                guard kdfName == "bcrypt" else { throw SSHKeyFileError.unsupportedEncryption("the \(kdfName) key derivation") }
                var options = SSHReader(kdfOptions)
                let salt = try options.readString()
                let rounds = try options.readUInt32()
                try options.expectEnd()
                guard let passphrase, !passphrase.isEmpty else { throw SSHKeyFileError.passphraseRequired }
                guard rounds >= 1, rounds <= maximumBcryptRounds else {
                    throw SSHKeyFileError.unsupportedEncryption("\(rounds) bcrypt rounds (PuggleDB opens keys with up to \(maximumBcryptRounds))")
                }
                guard let material = BcryptPBKDF.deriveKey(password: passphrase, salt: salt, rounds: Int(rounds), keyLength: cipher.keySize + cipher.ivSize) else {
                    throw SSHKeyFileError.damaged("its key derivation settings aren’t valid")
                }
                section = try cipher.decrypt(encrypted, tag: tag, key: Array(material[0..<cipher.keySize]), iv: Array(material[cipher.keySize...]))
            }

            var privateReader = SSHReader(section)
            let check1 = try privateReader.readUInt32()
            let check2 = try privateReader.readUInt32()
            guard check1 == check2 else { throw cipher.isNone ? SSHKeyFileError.damaged("its check numbers differ") : SSHKeyFileError.wrongPassphrase }
            let key = try openSSHPrivateFields(&privateReader)
            _ = try privateReader.readString() // The comment.
            for (index, byte) in privateReader.remaining.enumerated() where byte != UInt8(truncatingIfNeeded: index + 1) {
                throw SSHKeyFileError.damaged("its padding is wrong")
            }
            guard key.publicKey.blob == publicBlob else { throw SSHKeyFileError.damaged("its public and private halves don’t match") }
            return key
        } catch let error as SSHKeyFileError {
            throw error
        } catch let error as SSHKeyError {
            throw keyFileError(error)
        } catch {
            throw .damaged((error as? SSHWireError)?.description ?? "it can’t be read")
        }
    }

    /// One key's private fields: its type, then Ed25519's public and secret keys, ECDSA's curve, point and scalar, or
    /// RSA's n, e, d, iqmp, p and q.
    private static func openSSHPrivateFields(_ reader: inout SSHReader) throws -> SSHPrivateKey {
        let type = try reader.readText()
        try checkSupported(keyType: type)
        switch type {
        case SSHPublicKey.ed25519Type:
            let publicKey = try reader.readString()
            let secret = try reader.readString()
            guard publicKey.count == 32, secret.count == 64, Array(secret[32...]) == publicKey else {
                throw SSHKeyFileError.damaged("its Ed25519 key has the wrong length")
            }
            let key = try ed25519Key(seed: Array(secret[0..<32]))
            guard Array(key.publicKey.rawRepresentation) == publicKey else { throw SSHKeyFileError.damaged("its public and private halves don’t match") }
            return SSHPrivateKey(.ed25519(key))
        case SSHPublicKey.rsaType:
            let n = try reader.readPositiveMPInt()
            let e = try reader.readPositiveMPInt()
            let d = try reader.readPositiveMPInt()
            let iqmp = try reader.readPositiveMPInt()
            let p = try reader.readPositiveMPInt()
            let q = try reader.readPositiveMPInt()
            return SSHPrivateKey(.rsa(try RSAPrivateKey(modulus: n, publicExponent: e, privateExponent: d, p: p, q: q, coefficient: iqmp)))
        default:
            let curveName = try reader.readText()
            guard let curve = NamedCurve(rawValue: curveName), type == "ecdsa-sha2-" + curveName else {
                throw SSHKeyFileError.unsupportedKeyType(type)
            }
            let point = try reader.readString()
            let scalar = try reader.readPositiveMPInt()
            let key = try ecdsaKey(curve, scalar: scalar)
            guard key.publicKey.blob == SSHPublicKey.ecdsaBlob(curve, point: point) else { throw SSHKeyFileError.damaged("its public and private halves don’t match") }
            return key
        }
    }

    /// Refuses the key types PuggleDB doesn't sign with, naming them.
    private static func checkSupported(keyType: String) throws(SSHKeyFileError) {
        switch keyType {
        case SSHPublicKey.ed25519Type, SSHPublicKey.rsaType, "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521":
            return
        case "ssh-dss":
            throw .unsupportedKeyType("DSA")
        case _ where keyType.hasPrefix("sk-"):
            throw .unsupportedKeyType("security key (\(keyType))")
        case _ where keyType.contains("-cert-"):
            throw .unsupportedKeyType("certificate (\(keyType))")
        default:
            throw .unsupportedKeyType(keyType)
        }
    }

    // MARK: PEM: PKCS #1, SEC1 and legacy encryption

    /// PKCS #1 RSAPrivateKey: version 0, n, e, d, p, q, dP, dQ, qInv. Version 1 (more than two primes) is refused.
    static func pkcs1Key(_ der: [UInt8]) throws(SSHKeyFileError) -> SSHPrivateKey {
        do {
            let fields = try DERReader.single(der).children()
            guard fields.count >= 9 else { throw SSHKeyFileError.damaged("its RSA key has too few numbers") }
            guard try fields[0].smallInteger() == 0 else { throw SSHKeyFileError.unsupportedKeyType("multi-prime RSA") }
            let numbers = try fields[1...8].map { element throws(SSHWireError) in try element.positiveInteger() }
            return SSHPrivateKey(.rsa(try RSAPrivateKey(
                modulus: numbers[0], publicExponent: numbers[1], privateExponent: numbers[2], p: numbers[3], q: numbers[4],
                exponent1: numbers[5], exponent2: numbers[6], coefficient: numbers[7]
            )))
        } catch let error as SSHKeyFileError {
            throw error
        } catch let error as SSHKeyError {
            throw keyFileError(error)
        } catch {
            throw .damaged((error as? SSHWireError)?.description ?? "it can’t be read")
        }
    }

    /// SEC1 ECPrivateKey: version 1, the scalar, [0] the curve, [1] the public point. The curve comes from [0] or,
    /// inside PKCS #8, from the algorithm's parameters; when both are there they must agree.
    static func sec1Key(_ der: [UInt8], curve outerCurve: NamedCurve?) throws(SSHKeyFileError) -> SSHPrivateKey {
        do {
            let fields = try DERReader.single(der).children()
            guard fields.count >= 2, try fields[0].smallInteger() == 1 else { throw SSHKeyFileError.damaged("it isn’t a version 1 EC private key") }
            let scalar = try fields[1].octets()
            var curve = outerCurve
            var point: [UInt8]?
            for field in fields.dropFirst(2) {
                if field.tag == DERElement.contextSpecific(0) {
                    let inner = try curveParameter(DERReader.single(field.contents))
                    if let outerCurve, outerCurve != inner { throw SSHKeyFileError.damaged("it names two different curves") }
                    curve = inner
                } else if field.tag == DERElement.contextSpecific(1) {
                    point = try DERReader.single(field.contents).bits()
                }
            }
            guard let curve else { throw SSHKeyFileError.damaged("it doesn’t name its curve") }
            let key = try ecdsaKey(curve, scalar: Array(scalar.drop { $0 == 0 }))
            if let point, key.publicKey.blob != SSHPublicKey.ecdsaBlob(curve, point: point) {
                throw SSHKeyFileError.damaged("its public and private halves don’t match")
            }
            return key
        } catch let error as SSHKeyFileError {
            throw error
        } catch {
            throw .damaged((error as? SSHWireError)?.description ?? "it can’t be read")
        }
    }

    /// An EC curve given by name (an OBJECT IDENTIFIER) or by explicit parameters.
    private static func curveParameter(_ element: DERElement) throws -> NamedCurve {
        if element.tag == DERElement.objectIdentifier {
            let identifier = try element.objectIdentifier()
            guard let curve = NamedCurve(objectIdentifier: identifier) else { throw SSHKeyFileError.unsupportedKeyType("EC key on the curve \(identifier)") }
            return curve
        }
        return try NamedCurve(explicitParameters: element)
    }

    /// The DER inside a PEM block, decrypted first when its headers say it's encrypted (`Proc-Type: 4,ENCRYPTED`
    /// and `DEK-Info: <cipher>,<IV>`), with the key derived by MD5 from the passphrase and the IV's first 8 bytes.
    private static func decryptLegacyPEM(_ block: PEMBlock, passphrase: [UInt8]?) throws(SSHKeyFileError) -> [UInt8] {
        guard block.headers["Proc-Type"]?.contains("ENCRYPTED") == true else { return block.body }
        guard let info = block.headers["DEK-Info"] else { throw .damaged("it’s marked encrypted but has no DEK-Info") }
        let parts = info.split(separator: ",", maxSplits: 1).map { String($0).trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2, let iv = hexBytes(parts[1]) else { throw .damaged("its DEK-Info is damaged") }
        let algorithm: CCAlgorithm
        let keySize: Int
        let blockSize: Int
        switch parts[0].uppercased() {
        case "AES-128-CBC": (algorithm, keySize, blockSize) = (CCAlgorithm(kCCAlgorithmAES), 16, 16)
        case "AES-192-CBC": (algorithm, keySize, blockSize) = (CCAlgorithm(kCCAlgorithmAES), 24, 16)
        case "AES-256-CBC": (algorithm, keySize, blockSize) = (CCAlgorithm(kCCAlgorithmAES), 32, 16)
        case "DES-EDE3-CBC": (algorithm, keySize, blockSize) = (CCAlgorithm(kCCAlgorithm3DES), 24, 8)
        default: throw .unsupportedEncryption(parts[0])
        }
        guard iv.count == blockSize, !block.body.isEmpty, block.body.count % blockSize == 0 else { throw .damaged("its encrypted data has the wrong length") }
        guard let passphrase, !passphrase.isEmpty else { throw .passphraseRequired }
        let key = bytesToKey(password: passphrase, salt: Array(iv[0..<8]), keyLength: keySize)
        guard let der = cbcDecrypt(block.body, algorithm: algorithm, key: key, iv: iv, removingPadding: true) else { throw .wrongPassphrase }
        return der
    }

    /// Runs `parse`; for an encrypted block, a structure that doesn't read means the passphrase was wrong.
    private static func withWrongPassphraseWhenEncrypted(_ block: PEMBlock, _ parse: () throws(SSHKeyFileError) -> SSHPrivateKey) throws(SSHKeyFileError) -> SSHPrivateKey {
        do {
            return try parse()
        } catch .damaged where block.headers["Proc-Type"]?.contains("ENCRYPTED") == true {
            throw .wrongPassphrase
        }
    }

    /// The legacy PEM encryption's key derivation: MD5 over the previous block, the passphrase and the salt, one round.
    static func bytesToKey(password: [UInt8], salt: [UInt8], keyLength: Int) -> [UInt8] {
        var key: [UInt8] = []
        var previous: [UInt8] = []
        while key.count < keyLength {
            previous = Array(Insecure.MD5.hash(data: previous + password + salt))
            key += previous
        }
        return Array(key[0..<keyLength])
    }

    // MARK: PKCS #8

    /// PKCS #8 PrivateKeyInfo: a version, the algorithm and its parameters, and the key in an OCTET STRING.
    static func pkcs8Key(_ der: [UInt8]) throws(SSHKeyFileError) -> SSHPrivateKey {
        do {
            let fields = try DERReader.single(der).children()
            guard fields.count >= 3, try fields[0].smallInteger() <= 1 else { throw SSHKeyFileError.damaged("it isn’t a PKCS #8 private key") }
            let algorithm = try fields[1].children()
            guard let identifierElement = algorithm.first else { throw SSHKeyFileError.damaged("it doesn’t name its algorithm") }
            let identifier = try identifierElement.objectIdentifier()
            let keyBytes = try fields[2].octets()
            switch identifier {
            case "1.2.840.113549.1.1.1":
                return try pkcs1Key(keyBytes)
            case "1.2.840.10045.2.1":
                guard algorithm.count >= 2 else { throw SSHKeyFileError.damaged("it doesn’t name its curve") }
                return try sec1Key(keyBytes, curve: try curveParameter(algorithm[1]))
            case "1.3.101.112":
                let seed = try DERReader.single(keyBytes).octets()
                guard seed.count == 32 else { throw SSHKeyFileError.damaged("its Ed25519 key has the wrong length") }
                let key = try ed25519Key(seed: seed)
                if let publicField = fields.dropFirst(3).first(where: { $0.tag == 0x81 }) {
                    guard publicField.contents.first == 0, Array(publicField.contents.dropFirst()) == Array(key.publicKey.rawRepresentation) else {
                        throw SSHKeyFileError.damaged("its public and private halves don’t match")
                    }
                }
                return SSHPrivateKey(.ed25519(key))
            case "1.3.101.110": throw SSHKeyFileError.unsupportedKeyType("X25519 (a key-agreement key, which can’t sign)")
            case "1.3.101.111": throw SSHKeyFileError.unsupportedKeyType("X448 (a key-agreement key, which can’t sign)")
            case "1.3.101.113": throw SSHKeyFileError.unsupportedKeyType("Ed448")
            case "1.2.840.10040.4.1": throw SSHKeyFileError.unsupportedKeyType("DSA")
            case "1.2.840.113549.1.1.10": throw SSHKeyFileError.unsupportedKeyType("RSA-PSS")
            default: throw SSHKeyFileError.unsupportedKeyType("PKCS #8 key of type \(identifier)")
            }
        } catch let error as SSHKeyFileError {
            throw error
        } catch let error as SSHKeyError {
            throw keyFileError(error)
        } catch {
            throw .damaged((error as? SSHWireError)?.description ?? "it can’t be read")
        }
    }

    /// EncryptedPrivateKeyInfo with PBES2: PBKDF2 (HMAC-SHA-1, -224, -256, -384 or -512) and AES-CBC or 3DES-CBC.
    static func decryptPKCS8(_ der: [UInt8], passphrase: [UInt8]?) throws(SSHKeyFileError) -> [UInt8] {
        do {
            let fields = try DERReader.single(der).children()
            guard fields.count == 2 else { throw SSHKeyFileError.damaged("it isn’t an encrypted PKCS #8 key") }
            let scheme = try fields[0].children()
            let encrypted = try fields[1].octets()
            guard scheme.count == 2 else { throw SSHKeyFileError.damaged("its encryption scheme is damaged") }
            guard try scheme[0].objectIdentifier() == "1.2.840.113549.1.5.13" else {
                throw SSHKeyFileError.unsupportedEncryption("an encryption scheme older than PBES2")
            }
            let parameters = try scheme[1].children()
            guard parameters.count == 2 else { throw SSHKeyFileError.damaged("its PBES2 parameters are damaged") }
            let kdf = try parameters[0].children()
            guard kdf.count == 2 else { throw SSHKeyFileError.damaged("its key derivation is damaged") }
            let kdfIdentifier = try kdf[0].objectIdentifier()
            guard kdfIdentifier == "1.2.840.113549.1.5.12" else {
                throw SSHKeyFileError.unsupportedEncryption(kdfIdentifier == "1.3.6.1.4.1.11591.4.11" ? "scrypt" : "the key derivation \(kdfIdentifier)")
            }
            let kdfParameters = try kdf[1].children()
            guard kdfParameters.count >= 2 else { throw SSHKeyFileError.damaged("its PBKDF2 parameters are damaged") }
            let salt = try kdfParameters[0].octets()
            let iterations = try kdfParameters[1].smallInteger()
            var prf = CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1)
            var declaredKeyLength: Int?
            for field in kdfParameters.dropFirst(2) {
                if field.tag == DERElement.integer {
                    declaredKeyLength = try field.smallInteger()
                } else if field.tag == DERElement.sequence {
                    guard let identifier = try field.children().first?.objectIdentifier() else { throw SSHKeyFileError.damaged("its PRF is damaged") }
                    switch identifier {
                    case "1.2.840.113549.2.7": prf = CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1)
                    case "1.2.840.113549.2.8": prf = CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA224)
                    case "1.2.840.113549.2.9": prf = CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256)
                    case "1.2.840.113549.2.10": prf = CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA384)
                    case "1.2.840.113549.2.11": prf = CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA512)
                    default: throw SSHKeyFileError.unsupportedEncryption("PBKDF2 with the PRF \(identifier)")
                    }
                }
            }
            let cipher = try parameters[1].children()
            guard cipher.count == 2 else { throw SSHKeyFileError.damaged("its cipher is damaged") }
            let cipherIdentifier = try cipher[0].objectIdentifier()
            let iv = try cipher[1].octets()
            let algorithm: CCAlgorithm
            let keySize: Int
            let blockSize: Int
            switch cipherIdentifier {
            case "2.16.840.1.101.3.4.1.2": (algorithm, keySize, blockSize) = (CCAlgorithm(kCCAlgorithmAES), 16, 16)
            case "2.16.840.1.101.3.4.1.22": (algorithm, keySize, blockSize) = (CCAlgorithm(kCCAlgorithmAES), 24, 16)
            case "2.16.840.1.101.3.4.1.42": (algorithm, keySize, blockSize) = (CCAlgorithm(kCCAlgorithmAES), 32, 16)
            case "1.2.840.113549.3.7": (algorithm, keySize, blockSize) = (CCAlgorithm(kCCAlgorithm3DES), 24, 8)
            default: throw SSHKeyFileError.unsupportedEncryption("the cipher \(cipherIdentifier)")
            }
            guard declaredKeyLength == nil || declaredKeyLength == keySize else { throw SSHKeyFileError.damaged("its key length doesn’t fit its cipher") }
            guard iv.count == blockSize, !encrypted.isEmpty, encrypted.count % blockSize == 0, !salt.isEmpty else {
                throw SSHKeyFileError.damaged("its encrypted data has the wrong length")
            }
            guard iterations >= 1, iterations <= maximumPBKDF2Iterations else {
                throw SSHKeyFileError.unsupportedEncryption("\(iterations) PBKDF2 iterations")
            }
            guard let passphrase, !passphrase.isEmpty else { throw SSHKeyFileError.passphraseRequired }
            let key = Self.pbkdf2(password: passphrase, salt: salt, iterations: iterations, prf: prf, keyLength: keySize)
            guard let plain = cbcDecrypt(encrypted, algorithm: algorithm, key: key, iv: iv, removingPadding: true) else { throw SSHKeyFileError.wrongPassphrase }
            return plain
        } catch let error as SSHKeyFileError {
            throw error
        } catch {
            throw .damaged((error as? SSHWireError)?.description ?? "it can’t be read")
        }
    }

    // MARK: Keys and helpers

    private static func ed25519Key(seed: [UInt8]) throws(SSHKeyFileError) -> Curve25519.Signing.PrivateKey {
        guard let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed) else { throw .damaged("its Ed25519 key isn’t valid") }
        return key
    }

    /// An ECDSA key from its scalar (leading zeros dropped or not), padded to the curve's size.
    private static func ecdsaKey(_ curve: NamedCurve, scalar: [UInt8]) throws(SSHKeyFileError) -> SSHPrivateKey {
        let trimmed = Array(scalar.drop { $0 == 0 })
        guard !trimmed.isEmpty, trimmed.count <= curve.fieldSize else { throw .damaged("its EC private key has the wrong length") }
        let raw = [UInt8](repeating: 0, count: curve.fieldSize - trimmed.count) + trimmed
        do {
            switch curve {
            case .p256: return SSHPrivateKey(.p256(try P256.Signing.PrivateKey(rawRepresentation: raw)))
            case .p384: return SSHPrivateKey(.p384(try P384.Signing.PrivateKey(rawRepresentation: raw)))
            case .p521: return SSHPrivateKey(.p521(try P521.Signing.PrivateKey(rawRepresentation: raw)))
            }
        } catch {
            throw .damaged("its EC private key isn’t valid on its curve")
        }
    }

    private static func keyFileError(_ error: SSHKeyError) -> SSHKeyFileError {
        switch error {
        case .malformed(let detail): .damaged(detail)
        case .unsupportedType(let type): .unsupportedKeyType(type)
        case .weakRSA(let bits): .weakKey(bits: bits)
        case .oversizedRSA(let bits): .unsupportedKeyType("\(bits)-bit RSA")
        }
    }

    static func pbkdf2(password: [UInt8], salt: [UInt8], iterations: Int, prf: CCPseudoRandomAlgorithm, keyLength: Int) -> [UInt8] {
        var derived = [UInt8](repeating: 0, count: keyLength)
        let status = password.withUnsafeBufferPointer { passwordBuffer in
            passwordBuffer.withMemoryRebound(to: CChar.self) { characters in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), characters.baseAddress, password.count, salt, salt.count,
                                     prf, UInt32(clamping: iterations), &derived, keyLength)
            }
        }
        // CCKeyDerivationPBKDF fails only for invalid parameters, which these never are.
        precondition(status == kCCSuccess, "PBKDF2 failed with status \(status)")
        return derived
    }

    /// CBC decryption; with `removingPadding`, PKCS #7 padding must be valid (nil otherwise).
    static func cbcDecrypt(_ data: [UInt8], algorithm: CCAlgorithm, key: [UInt8], iv: [UInt8], removingPadding: Bool) -> [UInt8]? {
        var output = [UInt8](repeating: 0, count: data.count + 16)
        var moved = 0
        let status = CCCrypt(CCOperation(kCCDecrypt), algorithm, removingPadding ? CCOptions(kCCOptionPKCS7Padding) : 0,
                             key, key.count, iv, data, data.count, &output, output.count, &moved)
        guard status == kCCSuccess else { return nil }
        return Array(output[0..<moved])
    }

    private static func hexBytes(_ text: String) -> [UInt8]? {
        let digits = Array(text.utf8)
        guard digits.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = []
        for index in stride(from: 0, to: digits.count, by: 2) {
            guard let byte = UInt8(String(decoding: digits[index..<index + 2], as: UTF8.self), radix: 16) else { return nil }
            bytes.append(byte)
        }
        return bytes
    }
}

/// The ciphers that protect `openssh-key-v1` private key files, with the key and IV sizes bcrypt_pbkdf derives for them.
private struct KeyFileCipher {
    enum Mode {
        case none
        case counter
        case cbc(CCAlgorithm)
        case gcm
        case chaChaPoly
    }

    let mode: Mode
    let keySize: Int
    let ivSize: Int
    let blockSize: Int
    let tagSize: Int

    var isNone: Bool {
        if case .none = mode { true } else { false }
    }

    init?(name: String) {
        switch name {
        case "none": (mode, keySize, ivSize, blockSize, tagSize) = (.none, 0, 0, 8, 0)
        case "aes128-ctr": (mode, keySize, ivSize, blockSize, tagSize) = (.counter, 16, 16, 16, 0)
        case "aes192-ctr": (mode, keySize, ivSize, blockSize, tagSize) = (.counter, 24, 16, 16, 0)
        case "aes256-ctr": (mode, keySize, ivSize, blockSize, tagSize) = (.counter, 32, 16, 16, 0)
        case "aes128-cbc": (mode, keySize, ivSize, blockSize, tagSize) = (.cbc(CCAlgorithm(kCCAlgorithmAES)), 16, 16, 16, 0)
        case "aes192-cbc": (mode, keySize, ivSize, blockSize, tagSize) = (.cbc(CCAlgorithm(kCCAlgorithmAES)), 24, 16, 16, 0)
        case "aes256-cbc": (mode, keySize, ivSize, blockSize, tagSize) = (.cbc(CCAlgorithm(kCCAlgorithmAES)), 32, 16, 16, 0)
        case "3des-cbc": (mode, keySize, ivSize, blockSize, tagSize) = (.cbc(CCAlgorithm(kCCAlgorithm3DES)), 24, 8, 8, 0)
        case "aes128-gcm@openssh.com": (mode, keySize, ivSize, blockSize, tagSize) = (.gcm, 16, 12, 16, 16)
        case "aes256-gcm@openssh.com": (mode, keySize, ivSize, blockSize, tagSize) = (.gcm, 32, 12, 16, 16)
        case "chacha20-poly1305@openssh.com": (mode, keySize, ivSize, blockSize, tagSize) = (.chaChaPoly, 64, 0, 8, 16)
        default: return nil
        }
    }

    /// The private section in the clear. A tag that doesn't match means the passphrase is wrong.
    func decrypt(_ data: [UInt8], tag: [UInt8], key: [UInt8], iv: [UInt8]) throws(SSHKeyFileError) -> [UInt8] {
        switch mode {
        case .none:
            return data
        case .counter:
            guard let cipher = try? AESCounterMode(key: key, counter: iv) else { throw .damaged("its cipher couldn’t start") }
            var plain = data
            cipher.apply(&plain, range: 0..<plain.count)
            return plain
        case .cbc(let algorithm):
            guard let plain = SSHKeyFile.cbcDecrypt(data, algorithm: algorithm, key: key, iv: iv, removingPadding: false) else {
                throw .damaged("its cipher couldn’t start")
            }
            return plain
        case .gcm:
            do {
                let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: iv), ciphertext: data, tag: tag)
                return Array(try AES.GCM.open(box, using: SymmetricKey(data: key)))
            } catch {
                throw .wrongPassphrase
            }
        case .chaChaPoly:
            // As for packets: the tag's key from block 0 of the first key's stream (sequence number 0), the data
            // from block 1. The second key would only encrypt a length, which key files don't have.
            let mainKey = Array(key[0..<32])
            let polyKey = SSHPacketProtection.polyKey(mainKey: mainKey, sequenceNumber: 0)
            guard constantTimeEquals(Poly1305.tag(for: data, key: polyKey), tag) else { throw .wrongPassphrase }
            var plain = data
            ChaCha20.xor(&plain, key: mainKey, nonce: ChaCha20.sshNonce(sequenceNumber: 0), counter: 1)
            return plain
        }
    }
}

extension SSHPublicKey {
    /// An ECDSA key blob from a curve and a point, for comparing a file's public half with its private one.
    static func ecdsaBlob(_ curve: NamedCurve, point: [UInt8]) -> [UInt8] {
        var writer = SSHWriter()
        writer.writeText("ecdsa-sha2-" + curve.rawValue)
        writer.writeText(curve.rawValue)
        writer.writeString(point)
        return writer.bytes
    }
}
