import CryptoKit
import Foundation
import Security

/// MariaDB’s check of a certificate no authority signed (the one MariaDB 11.4 and later make for themselves when none is
/// set up): once signed in, the server proves it holds the account’s password by sending, in its OK packet’s info, 0x01
/// then SHA-256 of what it keeps of the password, the greeting’s 20-byte scramble and SHA-256 of its certificate, in hex.
/// Someone in between, with a certificate of their own, can’t make that value without the password.
///
/// Only a MariaDB connection whose TLS mode checks the certificate against the Mac’s authorities waits for the proof,
/// and only for a self-signed certificate; only mysql_native_password, ed25519 and parsec sign-ins with a password give
/// one. Otherwise the certificate’s own refusal stands.
struct MariaDBPendingCertificate: Hashable, Sendable {
    /// The server’s certificate, DER.
    var certificate: [UInt8]
    /// The sentence the certificate check refused it with, given when the proof doesn’t come.
    var refusal: String
}

enum MariaDBCertificateProof {
    /// Whether the OK packet’s info proves the certificate.
    static func proves(info: String, passwordHash: [UInt8], scramble: [UInt8], certificate: [UInt8]) -> Bool {
        guard info.hasPrefix("\u{1}") else { return false }
        let sent = info.dropFirst().trimmingCharacters(in: .whitespacesAndNewlines)
        return sent.count == 64 && sent.lowercased() == expected(passwordHash: passwordHash, scramble: scramble, certificate: certificate)
    }

    /// The proof for these values, in lower-case hex.
    static func expected(passwordHash: [UInt8], scramble: [UInt8], certificate: [UInt8]) -> String {
        var hasher = SHA256()
        hasher.update(data: passwordHash)
        hasher.update(data: Array(scramble.prefix(20)))
        hasher.update(data: Array(SHA256.hash(data: certificate)))
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// The certificate a chain is when it’s only one that names itself as its issuer; nil otherwise.
    static func selfSigned(_ trust: SecTrust) -> [UInt8]? {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], chain.count == 1, let certificate = chain.first,
              let issuer = SecCertificateCopyNormalizedIssuerSequence(certificate), let subject = SecCertificateCopyNormalizedSubjectSequence(certificate),
              (issuer as Data) == (subject as Data) else { return nil }
        return [UInt8](SecCertificateCopyData(certificate) as Data)
    }
}
