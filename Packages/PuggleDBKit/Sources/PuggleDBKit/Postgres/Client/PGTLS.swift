import CommonCrypto
import CryptoKit
import Foundation

/// How a profile's SSL mode turns into connection attempts, with its certificate settings read once.
struct PGTLSPlan: Sendable {
    let mode: PostgresSSLMode
    /// The certificate check the mode asks for, the profile's CA certificate and its client certificate; nil for
    /// `disable`.
    let options: TLSOptions?
    /// PostgreSQL 17's direct TLS (`sslnegotiation=direct`) instead of an SSLRequest.
    let isDirect: Bool
    /// The sign-in method needs TLS: an AWS IAM token goes only over TLS, and a client certificate is presented in it.
    let signInNeedsTLS: Bool

    /// - require, prefer and allow encrypt without checking the certificate; verify-ca checks that the profile's CA
    ///   certificate (or one the Mac trusts) signed it; verify-full checks the host name too.
    /// - A client certificate is presented when the profile signs in with one or its TLS settings use one.
    /// Throws `DatabaseError.configuration` for an unreadable CA or client certificate, or settings that can't work.
    init(profile: PostgresProfile, secrets: ConnectionSecrets) throws(DatabaseError) {
        mode = profile.sslMode
        let negotiation = profile.extraParameters["sslnegotiation"]
        isDirect = negotiation == "direct"
        signInNeedsTLS = profile.auth == .awsIAM || profile.auth == .clientCertificate
        let usesClientCertificate = profile.auth == .clientCertificate || profile.tls.usesClientCertificate
        guard mode != .disable else {
            if profile.auth == .clientCertificate {
                throw .configuration(message: "Signing in with a client certificate needs TLS. Choose an SSL mode other than disable.")
            }
            options = nil
            return
        }
        if isDirect, !mode.requiresTLS {
            throw .configuration(message: "Direct TLS (sslnegotiation=direct) needs the SSL mode require, verify-ca or verify-full.")
        }
        let settings = TLSSettings(
            isEnabled: true,
            caCertificate: profile.tls.caCertificate,
            allowsInvalidCertificates: mode != .verifyCA && mode != .verifyFull,
            allowsInvalidHostnames: mode != .verifyFull,
            usesClientCertificate: usesClientCertificate
        )
        options = try TLSOptions(settings: settings, secrets: secrets)
    }

    /// The first attempt: TLS for every mode but disable and allow.
    var first: PGTLSRequest? {
        switch mode {
        case .disable, .allow: nil
        case .prefer: options.map { PGTLSRequest(isRequired: false, options: $0) }
        case .require, .verifyCA, .verifyFull: options.map { PGTLSRequest(isRequired: true, options: $0, isDirect: isDirect, signInNeedsTLS: signInNeedsTLS) }
        }
    }

    /// The second attempt, after the first failed in a way the mode allows another try for: allow tries TLS after the
    /// server refused a plain connection; prefer tries without TLS after the handshake failed or the server refused the
    /// encrypted connection.
    var second: PGTLSRequest?? {
        switch mode {
        case .allow: options.map { .some(PGTLSRequest(isRequired: true, options: $0)) }
        case .prefer: .some(nil)
        default: nil
        }
    }
}

/// `tls-server-end-point` channel binding (RFC 5929): a hash of the server's certificate, with the hash function its
/// signature uses (SHA-256 for MD5 and SHA-1). SCRAM-SHA-256-PLUS mixes it into the proof, so a man in the middle who
/// ends TLS with a certificate of its own can't pass the client's proof on.
enum PGChannelBinding {
    static let type = "tls-server-end-point"

    /// The hash, or nil when the certificate can't be read or its signature algorithm names no hash (Ed25519).
    static func endPointHash(certificate der: [UInt8]) -> [UInt8]? {
        guard let algorithm = signatureHash(certificate: der) else { return nil }
        switch algorithm {
        case .sha224:
            var digest = [UInt8](repeating: 0, count: Int(CC_SHA224_DIGEST_LENGTH))
            der.withUnsafeBufferPointer { _ = CC_SHA224($0.baseAddress, CC_LONG($0.count), &digest) }
            return digest
        case .sha256: return Array(SHA256.hash(data: der))
        case .sha384: return Array(SHA384.hash(data: der))
        case .sha512: return Array(SHA512.hash(data: der))
        }
    }

    enum Hash: Hashable, Sendable {
        case sha224, sha256, sha384, sha512
    }

    /// The hash the certificate's signature uses, MD5 and SHA-1 counting as SHA-256.
    static func signatureHash(certificate der: [UInt8]) -> Hash? {
        do {
            var reader = DERReader(der)
            let certificate = try reader.read()
            let parts = try certificate.children()
            guard parts.count >= 3, parts[1].tag == DERElement.sequence else { return nil }
            let algorithm = try parts[1].children()
            guard let oid = try algorithm.first?.objectIdentifier() else { return nil }
            if oid == "1.2.840.113549.1.1.10", algorithm.count > 1 {
                return try pssHash(algorithm[1])
            }
            return hashes[oid]
        } catch {
            return nil
        }
    }

    /// Signature algorithms by OID: RSA (PKCS #1), ECDSA and DSA with each hash.
    private static let hashes: [String: Hash] = [
        "1.2.840.113549.1.1.4": .sha256, // md5WithRSAEncryption
        "1.2.840.113549.1.1.5": .sha256, // sha1WithRSAEncryption
        "1.2.840.113549.1.1.14": .sha224,
        "1.2.840.113549.1.1.11": .sha256,
        "1.2.840.113549.1.1.12": .sha384,
        "1.2.840.113549.1.1.13": .sha512,
        "1.2.840.10045.4.1": .sha256, // ecdsa-with-SHA1
        "1.2.840.10045.4.3.1": .sha224,
        "1.2.840.10045.4.3.2": .sha256,
        "1.2.840.10045.4.3.3": .sha384,
        "1.2.840.10045.4.3.4": .sha512,
        "1.2.840.10040.4.3": .sha256, // dsa-with-sha1
        "2.16.840.1.101.3.4.3.1": .sha224,
        "2.16.840.1.101.3.4.3.2": .sha256,
    ]

    /// RSASSA-PSS names its hash in its parameters (`[0] hashAlgorithm`, SHA-1 when left out).
    private static func pssHash(_ parameters: DERElement) throws(SSHWireError) -> Hash? {
        guard parameters.tag == DERElement.sequence else { return .sha256 }
        for field in try parameters.children() where field.tag == DERElement.contextSpecific(0) {
            var inner = DERReader(field.contents)
            let identifier = try inner.read()
            guard let oid = try identifier.children().first?.objectIdentifier() else { return nil }
            switch oid {
            case "1.3.14.3.2.26": return .sha256 // SHA-1
            case "2.16.840.1.101.3.4.2.4": return .sha224
            case "2.16.840.1.101.3.4.2.1": return .sha256
            case "2.16.840.1.101.3.4.2.2": return .sha384
            case "2.16.840.1.101.3.4.2.3": return .sha512
            default: return nil
            }
        }
        return .sha256
    }
}
