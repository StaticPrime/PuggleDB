import Foundation
import Security

/// The stand-in’s TLS identity, read from its PKCS #12 file into memory only (never into a keychain), and the PEM of the
/// CA certificate that issued it, for clients to trust.
///
/// `@unchecked Sendable`: it holds a `SecIdentity` and `SecCertificate`s, immutable Core Foundation objects that the
/// Security framework allows using from any thread, in `let`s.
package final class StandInIdentity: @unchecked Sendable {
    package let identity: SecIdentity
    /// The certificates the file holds, the identity’s own first.
    package let chain: [SecCertificate]
    /// The PEM of the chain’s self-signed CA certificate; empty when the file holds none.
    package let caPEM: String

    /// Reads the file at `path`. When it can’t be decoded (an encryption this macOS doesn’t read), the `-legacy` file
    /// beside it is tried. Throws a sentence when neither can be opened.
    package static func load(pkcs12Path path: String, password: String) throws -> StandInIdentity {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw StandInIdentityError(message: "The stand-in’s identity file \(url.path) couldn’t be read: \(error.localizedDescription)")
        }
        do {
            return try StandInIdentity(pkcs12: data, password: password, name: url.lastPathComponent)
        } catch let error as StandInIdentityError where error.isUndecodable {
            let legacy = URL(fileURLWithPath: url.deletingPathExtension().path + "-legacy.p12")
            guard let legacyData = try? Data(contentsOf: legacy) else { throw error }
            return try StandInIdentity(pkcs12: legacyData, password: password, name: legacy.lastPathComponent)
        }
    }

    /// Reads a PKCS #12 file’s contents.
    init(pkcs12 data: Data, password: String, name: String = "the identity") throws {
        guard #available(macOS 15, *) else {
            throw StandInIdentityError(message: "The stand-in needs macOS 15 or later, which reads TLS identities into memory without a keychain.")
        }
        let options: [String: Any] = [kSecImportExportPassphrase as String: password, kSecImportToMemoryOnly as String: true]
        var items: CFArray?
        let status = SecPKCS12Import(data as CFData, options as CFDictionary, &items)
        switch status {
        case errSecSuccess:
            break
        case errSecAuthFailed, errSecPkcs12VerifyFailure:
            throw StandInIdentityError(message: "\(name) couldn’t be opened: its password is wrong.")
        case errSecDecode, errSecUnknownFormat:
            throw StandInIdentityError(message: "\(name) couldn’t be read as a PKCS #12 file.", isUndecodable: true)
        default:
            let reason = (SecCopyErrorMessageString(status, nil) as String?) ?? "error \(status)"
            throw StandInIdentityError(message: "\(name) couldn’t be opened (\(reason)).", isUndecodable: true)
        }
        guard let entries = items as? [[String: Any]],
              let entry = entries.first(where: { $0[kSecImportItemIdentity as String] != nil }),
              let value = entry[kSecImportItemIdentity as String] as CFTypeRef?,
              CFGetTypeID(value) == SecIdentityGetTypeID() else {
            throw StandInIdentityError(message: "\(name) holds no certificate with its private key.")
        }
        // Checked just above: the value’s Core Foundation type is SecIdentity.
        identity = unsafeDowncast(value, to: SecIdentity.self)
        var chain = (entry[kSecImportItemCertChain as String] as? [SecCertificate]) ?? []
        if chain.isEmpty {
            var leaf: SecCertificate?
            if SecIdentityCopyCertificate(identity, &leaf) == errSecSuccess, let leaf { chain = [leaf] }
        }
        self.chain = chain
        caPEM = chain.first(where: Self.isSelfSigned).map(Self.pem) ?? ""
    }

    /// Whether a certificate’s subject is its issuer.
    private static func isSelfSigned(_ certificate: SecCertificate) -> Bool {
        guard let subject = SecCertificateCopyNormalizedSubjectSequence(certificate),
              let issuer = SecCertificateCopyNormalizedIssuerSequence(certificate) else { return false }
        return (subject as Data) == (issuer as Data)
    }

    /// The certificate as PEM, 64 characters a line.
    static func pem(_ certificate: SecCertificate) -> String {
        let base64 = (SecCertificateCopyData(certificate) as Data).base64EncodedString()
        var lines: [Substring] = []
        var rest = base64[...]
        while !rest.isEmpty {
            lines.append(rest.prefix(64))
            rest = rest.dropFirst(64)
        }
        return "-----BEGIN CERTIFICATE-----\n" + lines.joined(separator: "\n") + "\n-----END CERTIFICATE-----\n"
    }
}

/// Why the stand-in’s identity couldn’t be read, in a sentence.
struct StandInIdentityError: Error, LocalizedError, Sendable {
    var message: String
    /// Whether the file couldn’t be decoded at all, so its legacy twin may be worth a try.
    var isUndecodable = false

    var errorDescription: String? { message }
}
