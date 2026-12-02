import Foundation
import Security

/// How a profile’s TLS mode and certificate authorities turn into what each connection asks for, read once per
/// session:
///
/// - Disabled never sends an SSLRequest. Preferred asks for TLS when the server offers it and goes on without it only
///   when the server offers none; a failed handshake still fails. Required, Verify CA and Verify Identity fail when the
///   server offers no TLS.
/// - Preferred and Required don’t check the certificate. Verify CA checks that a trusted authority signed it; Verify
///   Identity also checks that it names the host connected to, in its subject alternative names (never its common
///   name, which macOS doesn’t trust for names).
/// - The authorities are the Amazon RDS roots built into PuggleDB, the Mac’s, or one copied into the profile; a client
///   certificate is presented when the profile’s TLS settings use one. TLS is 1.2 or later.
struct MySQLTLSPlan: Sendable {
    let mode: MySQLTLSMode
    let authorities: MySQLCertificateAuthorities
    /// The certificate checks and identity, read once; nil for Disabled.
    let options: TLSOptions?

    /// Throws `DatabaseError.configuration` for an unreadable CA or client certificate.
    init(profile: MySQLProfile, secrets: ConnectionSecrets) throws(DatabaseError) {
        mode = profile.tlsMode
        authorities = profile.certificateAuthorities
        guard mode != .disabled else {
            options = nil
            return
        }
        var authority: CACertificate?
        if mode.verifiesCertificate {
            switch profile.certificateAuthorities {
            case .amazonRDS:
                let roots = AmazonRDSCertificates.roots
                authority = CACertificate(fileName: "Amazon RDS", pem: roots.map(\.pem).joined(separator: "\n"))
            case .system:
                authority = nil
            case .custom(let certificate):
                authority = certificate
            }
        }
        let settings = TLSSettings(isEnabled: true, caCertificate: authority, allowsInvalidCertificates: !mode.verifiesCertificate,
                                   allowsInvalidHostnames: !mode.verifiesHostName, usesClientCertificate: profile.tls.usesClientCertificate)
        options = try TLSOptions(settings: settings, secrets: secrets)
    }

    /// A plan without certificate files, for tests.
    init(mode: MySQLTLSMode, authorities: MySQLCertificateAuthorities = .system, options: TLSOptions?) {
        self.mode = mode
        self.authorities = authorities
        self.options = options
    }

    /// What the connection does with a server that does or doesn’t offer TLS: start TLS, go on without it, or refuse.
    enum Decision: Hashable, Sendable {
        case startTLS
        case plain
        case refuse
    }

    /// The decision for a mode and whether the server offers TLS (`CLIENT_SSL` in its greeting).
    static func decision(mode: MySQLTLSMode, serverOffersTLS: Bool) -> Decision {
        switch mode {
        case .disabled: .plain
        case .preferred: serverOffersTLS ? .startTLS : .plain
        case .required, .verifyCA, .verifyIdentity: serverOffersTLS ? .startTLS : .refuse
        }
    }

    /// OpenSSL’s name for a negotiated cipher suite, as MySQL’s `Ssl_cipher` reports it: TLS 1.3’s names are IANA’s.
    static func cipherName(_ suite: tls_ciphersuite_t) -> String {
        switch suite.rawValue {
        case 0x1301: "TLS_AES_128_GCM_SHA256"
        case 0x1302: "TLS_AES_256_GCM_SHA384"
        case 0x1303: "TLS_CHACHA20_POLY1305_SHA256"
        case 0xC02B: "ECDHE-ECDSA-AES128-GCM-SHA256"
        case 0xC02C: "ECDHE-ECDSA-AES256-GCM-SHA384"
        case 0xC02F: "ECDHE-RSA-AES128-GCM-SHA256"
        case 0xC030: "ECDHE-RSA-AES256-GCM-SHA384"
        case 0xCCA8: "ECDHE-RSA-CHACHA20-POLY1305"
        case 0xCCA9: "ECDHE-ECDSA-CHACHA20-POLY1305"
        case 0xC023: "ECDHE-ECDSA-AES128-SHA256"
        case 0xC024: "ECDHE-ECDSA-AES256-SHA384"
        case 0xC027: "ECDHE-RSA-AES128-SHA256"
        case 0xC028: "ECDHE-RSA-AES256-SHA384"
        case 0x009C: "AES128-GCM-SHA256"
        case 0x009D: "AES256-GCM-SHA384"
        default: String(format: "0x%04X", suite.rawValue)
        }
    }
}
