import CommonCrypto
import CryptoKit
import Foundation
import Security

/// The certificates and keys an imported connection carries in the file itself, made into what PuggleDB keeps: a CA
/// certificate’s PEM as it is, and a client certificate with its private key as a PKCS #12 file, which is how
/// connections keep client certificates.
enum RedisConnectionImportCertificates {
    /// One PEM block: its label (“CERTIFICATE”, “RSA PRIVATE KEY”) and its bytes.
    struct Block {
        var label: String
        var der: Data
        /// Whether its headers say it’s encrypted (`Proc-Type: 4,ENCRYPTED`).
        var isEncrypted: Bool
    }

    /// Every PEM block in the text, in order.
    static func blocks(_ pem: String) -> [Block] {
        var blocks: [Block] = []
        var rest = pem[...]
        while let begin = rest.range(of: "-----BEGIN "), let labelEnd = rest.range(of: "-----", range: begin.upperBound..<rest.endIndex) {
            let label = String(rest[begin.upperBound..<labelEnd.lowerBound])
            guard let end = rest.range(of: "-----END " + label + "-----", range: labelEnd.upperBound..<rest.endIndex) else { break }
            let body = rest[labelEnd.upperBound..<end.lowerBound]
            let isEncrypted = body.contains("Proc-Type:") && body.contains("ENCRYPTED")
            let base64 = body.split(whereSeparator: \.isNewline).filter { !$0.contains(":") }.joined()
            if let der = Data(base64Encoded: base64, options: .ignoreUnknownCharacters) {
                blocks.append(Block(label: label, der: der, isEncrypted: isEncrypted))
            }
            rest = rest[end.upperBound...]
        }
        return blocks
    }

    /// Whether the text holds a PEM block at all (rather than, say, a file’s path).
    static func isPEM(_ text: String) -> Bool {
        text.contains("-----BEGIN ")
    }

    /// Whether the text is a PEM certificate (one or more) that the system reads.
    static func isCertificate(_ pem: String) -> Bool {
        let certificates = blocks(pem).filter { $0.label == "CERTIFICATE" }
        return !certificates.isEmpty && certificates.allSatisfy { SecCertificateCreateWithData(nil, $0.der as CFData) != nil }
    }

    /// A PKCS #12 file holding the PEM certificate (its first) and its PEM private key (PKCS #8, or PKCS #1 RSA, or SEC1 EC),
    /// locked with `password`. Throws a sentence saying what’s wrong with either.
    static func pkcs12(certificate certificatePEM: String, key keyPEM: String, password: String) throws(TransferError) -> Data {
        guard let certificate = blocks(certificatePEM).first(where: { $0.label == "CERTIFICATE" }),
              SecCertificateCreateWithData(nil, certificate.der as CFData) != nil else {
            throw TransferError("its client certificate isn’t a PEM certificate")
        }
        let key = try privateKeyInfo(keyPEM)
        return RedisConnectionImportPKCS12.make(certificate: certificate.der, privateKeyInfo: key, password: password)
    }

    /// The private key as PKCS #8 `PrivateKeyInfo`.
    static func privateKeyInfo(_ pem: String) throws(TransferError) -> Data {
        guard let block = blocks(pem).first(where: { $0.label.hasSuffix("PRIVATE KEY") }) else {
            throw TransferError("its client key isn’t a PEM private key")
        }
        if block.isEncrypted || block.label == "ENCRYPTED PRIVATE KEY" {
            throw TransferError("its client key is encrypted, and the file doesn’t say how to open it")
        }
        switch block.label {
        case "PRIVATE KEY":
            return block.der
        case "RSA PRIVATE KEY":
            let algorithm = RedisConnectionImportDER.sequence([RedisConnectionImportDER.oid([1, 2, 840, 113549, 1, 1, 1]), RedisConnectionImportDER.null])
            return RedisConnectionImportDER.sequence([RedisConnectionImportDER.integer(0), algorithm, RedisConnectionImportDER.octetString(block.der)])
        case "EC PRIVATE KEY":
            // SEC1’s ECPrivateKey names its curve in [0]; PKCS #8 names it in the algorithm instead.
            guard let fields = RedisConnectionImportDER.elements(of: block.der), let parameters = fields.first(where: { $0.tag == 0xA0 }),
                  let curve = RedisConnectionImportDER.elements(ofContents: parameters.contents)?.first, curve.tag == 0x06 else {
                throw TransferError("its client key is an EC key that doesn’t name its curve")
            }
            let algorithm = RedisConnectionImportDER.sequence([RedisConnectionImportDER.oid([1, 2, 840, 10045, 2, 1]), curve.raw])
            return RedisConnectionImportDER.sequence([RedisConnectionImportDER.integer(0), algorithm, RedisConnectionImportDER.octetString(block.der)])
        default:
            throw TransferError("its client key is a kind PuggleDB can’t use for TLS (\(block.label))")
        }
    }

    /// A password for a PKCS #12 file PuggleDB makes: random, kept beside it as its password secret.
    static func randomPassword() -> String {
        var bytes = [UInt8](repeating: 0, count: 18)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64EncodedString()
    }
}

/// Writes PKCS #12 files the way every version of macOS reads them: the certificate in a certificate bag, the private
/// key in a shrouded key bag (triple DES, keyed from the password with PKCS #12’s own derivation and SHA-1), both
/// marked with one local key ID, and the whole sealed with an HMAC-SHA-1.
enum RedisConnectionImportPKCS12 {
    static let iterations = 2048

    static func make(certificate: Data, privateKeyInfo: Data, password: String) -> Data {
        let localKeyID = Data(Insecure.SHA1.hash(data: certificate))
        let attributes = RedisConnectionImportDER.set([RedisConnectionImportDER.sequence([RedisConnectionImportDER.oid([1, 2, 840, 113549, 1, 9, 21]), RedisConnectionImportDER.set([RedisConnectionImportDER.octetString(localKeyID)])])])
        let certificateBag = RedisConnectionImportDER.sequence([
            RedisConnectionImportDER.oid([1, 2, 840, 113549, 1, 12, 10, 1, 3]),
            RedisConnectionImportDER.explicit(0, RedisConnectionImportDER.sequence([RedisConnectionImportDER.oid([1, 2, 840, 113549, 1, 9, 22, 1]), RedisConnectionImportDER.explicit(0, RedisConnectionImportDER.octetString(certificate))])),
            attributes,
        ])
        let salt = random(8)
        let key = derive(password: password, salt: salt, id: 1, length: 24)
        let iv = derive(password: password, salt: salt, id: 2, length: 8)
        let encrypted = tripleDES(Array(privateKeyInfo), key: key, iv: iv)
        let keyBag = RedisConnectionImportDER.sequence([
            RedisConnectionImportDER.oid([1, 2, 840, 113549, 1, 12, 10, 1, 2]),
            RedisConnectionImportDER.explicit(0, RedisConnectionImportDER.sequence([
                RedisConnectionImportDER.sequence([RedisConnectionImportDER.oid([1, 2, 840, 113549, 1, 12, 1, 3]),
                                   RedisConnectionImportDER.sequence([RedisConnectionImportDER.octetString(Data(salt)), RedisConnectionImportDER.integer(iterations)])]),
                RedisConnectionImportDER.octetString(Data(encrypted)),
            ])),
            attributes,
        ])
        let authenticatedSafe = RedisConnectionImportDER.sequence([data(RedisConnectionImportDER.sequence([certificateBag])), data(RedisConnectionImportDER.sequence([keyBag]))])
        let macSalt = random(8)
        let macKey = SymmetricKey(data: derive(password: password, salt: macSalt, id: 3, length: 20))
        let mac = Data(HMAC<Insecure.SHA1>.authenticationCode(for: authenticatedSafe, using: macKey))
        let macData = RedisConnectionImportDER.sequence([
            RedisConnectionImportDER.sequence([RedisConnectionImportDER.sequence([RedisConnectionImportDER.oid([1, 3, 14, 3, 2, 26]), RedisConnectionImportDER.null]), RedisConnectionImportDER.octetString(mac)]),
            RedisConnectionImportDER.octetString(Data(macSalt)),
            RedisConnectionImportDER.integer(iterations),
        ])
        return RedisConnectionImportDER.sequence([RedisConnectionImportDER.integer(3), data(authenticatedSafe), macData])
    }

    /// A `ContentInfo` of type data around the bytes.
    private static func data(_ contents: Data) -> Data {
        RedisConnectionImportDER.sequence([RedisConnectionImportDER.oid([1, 2, 840, 113549, 1, 7, 1]), RedisConnectionImportDER.explicit(0, RedisConnectionImportDER.octetString(contents))])
    }

    private static func random(_ count: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        return bytes
    }

    /// PKCS #12’s key derivation (RFC 7292, appendix B.2) with SHA-1: `id` 1 for a key, 2 for an IV, 3 for a MAC key.
    static func derive(password: String, salt: [UInt8], id: UInt8, length: Int, iterations: Int = iterations) -> [UInt8] {
        let blockSize = 64
        var passwordBytes: [UInt8] = []
        for unit in password.utf16 { passwordBytes += [UInt8(unit >> 8), UInt8(unit & 0xFF)] }
        passwordBytes += [0, 0]
        func filled(_ bytes: [UInt8]) -> [UInt8] {
            guard !bytes.isEmpty else { return [] }
            let count = blockSize * ((bytes.count + blockSize - 1) / blockSize)
            return (0..<count).map { bytes[$0 % bytes.count] }
        }
        let diversifier = [UInt8](repeating: id, count: blockSize)
        var input = filled(salt) + filled(passwordBytes)
        var result: [UInt8] = []
        while result.count < length {
            var digest = Array(Insecure.SHA1.hash(data: diversifier + input))
            for _ in 1..<max(iterations, 1) { digest = Array(Insecure.SHA1.hash(data: digest)) }
            result += digest
            let addend = (0..<blockSize).map { digest[$0 % digest.count] }
            for start in stride(from: 0, to: input.count, by: blockSize) {
                var carry: UInt16 = 1
                for offset in stride(from: blockSize - 1, through: 0, by: -1) {
                    let sum = UInt16(input[start + offset]) + UInt16(addend[offset]) + carry
                    input[start + offset] = UInt8(sum & 0xFF)
                    carry = sum >> 8
                }
            }
        }
        return Array(result.prefix(length))
    }

    /// Triple DES in CBC mode with PKCS #7 padding.
    private static func tripleDES(_ input: [UInt8], key: [UInt8], iv: [UInt8]) -> [UInt8] {
        var output = [UInt8](repeating: 0, count: input.count + kCCBlockSize3DES)
        var written = 0
        let status = CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithm3DES), CCOptions(kCCOptionPKCS7Padding), key, key.count, iv, input, input.count,
                             &output, output.count, &written)
        return status == kCCSuccess ? Array(output.prefix(written)) : []
    }
}

/// DER, as far as certificates and keys need it: writing the few types they use, and reading a sequence’s elements.
enum RedisConnectionImportDER {
    struct Element {
        var tag: UInt8
        var contents: Data
        /// The element whole: tag, length and contents.
        var raw: Data
    }

    static func element(_ tag: UInt8, _ contents: Data) -> Data {
        var bytes: [UInt8] = [tag]
        if contents.count < 0x80 {
            bytes.append(UInt8(contents.count))
        } else {
            var length = contents.count
            var digits: [UInt8] = []
            while length > 0 {
                digits.insert(UInt8(length & 0xFF), at: 0)
                length >>= 8
            }
            bytes.append(0x80 | UInt8(digits.count))
            bytes += digits
        }
        return Data(bytes) + contents
    }

    static func sequence(_ items: [Data]) -> Data { element(0x30, items.reduce(Data(), +)) }
    static func set(_ items: [Data]) -> Data { element(0x31, items.reduce(Data(), +)) }
    static func octetString(_ bytes: Data) -> Data { element(0x04, bytes) }
    static func explicit(_ number: UInt8, _ inner: Data) -> Data { element(0xA0 | number, inner) }
    static let null = Data([0x05, 0x00])

    static func integer(_ value: Int) -> Data {
        var bytes: [UInt8] = []
        var rest = value
        repeat {
            bytes.insert(UInt8(rest & 0xFF), at: 0)
            rest >>= 8
        } while rest > 0
        if bytes[0] & 0x80 != 0 { bytes.insert(0, at: 0) }
        return element(0x02, Data(bytes))
    }

    static func oid(_ arcs: [UInt]) -> Data {
        var bytes: [UInt8] = [UInt8(arcs[0] * 40 + arcs[1])]
        for arc in arcs.dropFirst(2) {
            var digits: [UInt8] = [UInt8(arc & 0x7F)]
            var rest = arc >> 7
            while rest > 0 {
                digits.insert(UInt8(rest & 0x7F) | 0x80, at: 0)
                rest >>= 7
            }
            bytes += digits
        }
        return element(0x06, Data(bytes))
    }

    /// The elements inside a DER sequence (or set); nil when it doesn’t read.
    static func elements(of der: Data) -> [Element]? {
        guard let outer = read(Array(der)[...])?.element, outer.tag == 0x30 || outer.tag == 0x31 else { return nil }
        return elements(ofContents: outer.contents)
    }

    /// The elements laid end to end in some contents; nil when they don’t read.
    static func elements(ofContents contents: Data) -> [Element]? {
        var rest = Array(contents)[...]
        var found: [Element] = []
        while !rest.isEmpty {
            guard let next = read(rest) else { return nil }
            found.append(next.element)
            rest = next.rest
        }
        return found
    }

    private static func read(_ bytes: ArraySlice<UInt8>) -> (element: Element, rest: ArraySlice<UInt8>)? {
        guard bytes.count >= 2 else { return nil }
        let start = bytes.startIndex
        let tag = bytes[start]
        var length = Int(bytes[start + 1])
        var header = 2
        if length & 0x80 != 0 {
            let digits = length & 0x7F
            guard digits > 0, digits <= 4, bytes.count >= 2 + digits else { return nil }
            length = 0
            for index in 0..<digits { length = length << 8 | Int(bytes[start + 2 + index]) }
            header += digits
        }
        guard bytes.count >= header + length else { return nil }
        let contents = Data(bytes[(start + header)..<(start + header + length)])
        let raw = Data(bytes[start..<(start + header + length)])
        return (Element(tag: tag, contents: contents, raw: raw), bytes[(start + header + length)...])
    }
}
