import Foundation
import Security

/// The certificate authorities a profile trusts instead of the system's, read from PEM.
///
/// `@unchecked Sendable`: it holds only `SecCertificate`s, immutable Core Foundation objects that
/// the Security framework allows using from any thread, in a `let` array.
final class CertificateList: @unchecked Sendable {
    let certificates: [SecCertificate]

    /// Every `-----BEGIN CERTIFICATE-----` block in `pem`. Throws `.configuration` naming the file
    /// when there's none, or one isn't a certificate.
    init(pem: String, fileName: String) throws(DatabaseError) {
        let blocks = Self.pemBlocks(pem)
        guard !blocks.isEmpty else {
            throw .configuration(message: "The CA certificate “\(fileName)” couldn’t be read: it holds no PEM certificate (-----BEGIN CERTIFICATE-----).")
        }
        var certificates: [SecCertificate] = []
        for (index, block) in blocks.enumerated() {
            guard let der = Data(base64Encoded: block, options: .ignoreUnknownCharacters),
                  let certificate = SecCertificateCreateWithData(nil, der as CFData) else {
                throw .configuration(message: "The CA certificate “\(fileName)” couldn’t be read: certificate \(index + 1) in it is damaged.")
            }
            certificates.append(certificate)
        }
        self.certificates = certificates
    }

    /// The base64 text of each certificate block, in order.
    static func pemBlocks(_ pem: String) -> [String] {
        let begin = "-----BEGIN CERTIFICATE-----"
        let end = "-----END CERTIFICATE-----"
        var blocks: [String] = []
        var rest = pem[...]
        while let start = rest.range(of: begin), let stop = rest.range(of: end, range: start.upperBound..<rest.endIndex) {
            blocks.append(String(rest[start.upperBound..<stop.lowerBound]))
            rest = rest[stop.upperBound...]
        }
        return blocks
    }
}

/// A TLS client certificate with its private key, opened from a PKCS #12 (.p12) file.
///
/// On macOS 15 and later the identity is kept in memory only, so the user's keychain isn't
/// touched. macOS 14 has no in-memory import: the identity goes to the app's data-protection
/// keychain, or, for a process without a keychain entitlement (tests, a command-line tool), to the
/// default keychain.
///
/// `@unchecked Sendable`: it holds a `SecIdentity` and a `String` in `let`s; a `SecIdentity` is an
/// immutable Core Foundation object that the Security framework allows using from any thread.
final class ClientIdentity: @unchecked Sendable {
    let identity: SecIdentity
    /// The certificate's subject summary (usually its common name).
    let subjectSummary: String?

    init(pkcs12 data: Data, password: String) throws(DatabaseError) {
        var items: CFArray?
        var status = SecPKCS12Import(data as CFData, Self.importOptions(password: password, dataProtection: true) as CFDictionary, &items)
        if status == errSecMissingEntitlement {
            status = SecPKCS12Import(data as CFData, Self.importOptions(password: password, dataProtection: false) as CFDictionary, &items)
        }
        switch status {
        case errSecSuccess:
            break
        case errSecAuthFailed, errSecPkcs12VerifyFailure:
            throw .configuration(message: "The client certificate couldn’t be opened: its password is wrong.")
        case errSecDecode, errSecUnknownFormat:
            throw .configuration(message: "The client certificate couldn’t be read: it isn’t a PKCS #12 (.p12) file.")
        default:
            throw .configuration(message: "The client certificate couldn’t be opened (\(Self.describe(status))).")
        }
        guard let entries = items as? [[String: Any]],
              let entry = entries.first(where: { $0[kSecImportItemIdentity as String] != nil }),
              let value = entry[kSecImportItemIdentity as String] as CFTypeRef?,
              CFGetTypeID(value) == SecIdentityGetTypeID() else {
            throw .configuration(message: "The client certificate file holds no certificate with its private key.")
        }
        // Checked just above: the value's Core Foundation type is SecIdentity.
        let identity = unsafeDowncast(value, to: SecIdentity.self)
        self.identity = identity
        var certificate: SecCertificate?
        if SecIdentityCopyCertificate(identity, &certificate) == errSecSuccess, let certificate {
            subjectSummary = SecCertificateCopySubjectSummary(certificate) as String?
        } else {
            subjectSummary = nil
        }
    }

    private static func importOptions(password: String, dataProtection: Bool) -> [String: Any] {
        var options: [String: Any] = [kSecImportExportPassphrase as String: password]
        if #available(macOS 15, *) {
            options[kSecImportToMemoryOnly as String] = true
        } else if dataProtection {
            options[kSecUseDataProtectionKeychain as String] = true
        }
        return options
    }

    private static func describe(_ status: OSStatus) -> String {
        if let message = SecCopyErrorMessageString(status, nil) as String? { return message }
        return "error \(status)"
    }
}
