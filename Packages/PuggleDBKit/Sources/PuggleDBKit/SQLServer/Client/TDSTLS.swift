import Foundation
import Network
import Security

/// A profile’s encryption and certificate settings, read once: what each connection asks for and how it checks the
/// server’s certificate.
struct TDSTLSPlan: Sendable {
    let encryption: SQLServerEncryption
    /// Accept any certificate (TrustServerCertificate). Strict encryption ignores it.
    let trustsServerCertificate: Bool
    /// The name the certificate must carry instead of the host (HostNameInCertificate).
    let expectedName: String?
    /// The server’s own certificate (DER), when it’s pinned: that certificate and no other is accepted.
    let pinnedCertificate: [UInt8]?
    /// The certificate authorities to trust instead of the Mac’s.
    let anchors: CertificateList?

    /// Reads the profile’s pinned certificate and CA. Throws `DatabaseError.configuration` for one that can’t be read.
    init(profile: SQLServerProfile) throws(DatabaseError) {
        encryption = profile.encryption
        trustsServerCertificate = profile.trustServerCertificate && profile.encryption != .strict
        expectedName = profile.hostNameInCertificate.flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0.trimmingCharacters(in: .whitespaces) }
        if let pinned = profile.serverCertificate {
            let list = try CertificateList(pem: pinned.pem, fileName: pinned.fileName)
            guard let first = list.certificates.first else {
                throw .configuration(message: "The pinned server certificate “\(pinned.fileName)” holds no certificate.")
            }
            pinnedCertificate = [UInt8](SecCertificateCopyData(first) as Data)
        } else {
            pinnedCertificate = nil
        }
        anchors = try profile.tls.caCertificate.map { ca throws(DatabaseError) in try CertificateList(pem: ca.pem, fileName: ca.fileName) }
    }

    /// Whether a TDS 7.x connection the server agreed to encrypt checks the certificate: a pinned one always; otherwise
    /// when its PRELOGIN says so (`validates`) and the profile doesn’t trust any certificate. Strict ones always do.
    func checksCertificate(validates: Bool) -> Bool {
        pinnedCertificate != nil || (validates && !trustsServerCertificate)
    }

    /// TLS for one connection to `host`: TLS 1.2 only for TDS 7.x (whose handshake travels in PRELOGIN packets, so no
    /// False Start and no resumption keep its flights predictable), or TLS 1.2 and later with ALPN `tds/8.0` for
    /// strict. Strict connections don’t resume TLS sessions either: a resumed one’s certificate isn’t checked, so a session
    /// made under other settings would let the next connection to that server skip its check (see
    /// `NetworkTransport.makeTLSOptions`). SNI names the host (never an IP address). The certificate check follows the
    /// plan; `validates` says, when the check runs, whether this connection checks at all (Optional encryption doesn’t
    /// when the server doesn’t force it), and `checked` is set once the check has passed.
    func options(host: String, strict: Bool, queue: DispatchQueue, trustFailure: TrustFailure, checked: LockedValue<Bool>,
                 validates: @escaping @Sendable () -> Bool) -> NWProtocolTLS.Options {
        let options = NWProtocolTLS.Options()
        let security = options.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(security, .TLSv12)
        if strict {
            sec_protocol_options_add_tls_application_protocol(security, "tds/8.0")
        } else {
            sec_protocol_options_set_max_tls_protocol_version(security, .TLSv12)
            sec_protocol_options_set_tls_false_start_enabled(security, false)
        }
        sec_protocol_options_set_tls_resumption_enabled(security, false)
        sec_protocol_options_set_tls_tickets_enabled(security, false)
        if !NetworkTransport.isIPAddress(host) {
            sec_protocol_options_set_tls_server_name(security, host)
        }
        let pinned = pinnedCertificate
        let trusts = trustsServerCertificate && !strict
        let name = expectedName ?? host
        let anchors = anchors
        sec_protocol_options_set_verify_block(security, { _, trustReference, complete in
            let trust = sec_trust_copy_ref(trustReference).takeRetainedValue()
            let finish: (Bool) -> Void = { passed in
                if passed { checked.set(true) }
                complete(passed)
            }
            if let pinned {
                Self.checkPinned(trust, pinned: pinned, queue: queue, trustFailure: trustFailure, complete: finish)
                return
            }
            guard !trusts, strict || validates() else {
                complete(true)
                return
            }
            SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, name as CFString))
            if let anchors {
                SecTrustSetAnchorCertificates(trust, anchors.certificates as CFArray)
                SecTrustSetAnchorCertificatesOnly(trust, true)
            }
            let status = SecTrustEvaluateAsyncWithError(trust, queue) { _, trusted, error in
                if !trusted {
                    let advice = strict ? "" : " For a server with its own self-signed certificate, pin that certificate or trust the server certificate in the connection’s settings."
                    trustFailure.record(TrustFailure.message(for: error, host: name, hasCustomCA: anchors != nil, wording: .sqlServer) + advice)
                }
                finish(trusted)
            }
            if status != errSecSuccess {
                trustFailure.record("The server’s certificate couldn’t be checked (\(status)).")
                complete(false)
            }
        }, queue)
        return options
    }

    /// A pinned certificate is accepted when the server’s is byte for byte the same and within its dates; the chain and
    /// the host name aren’t checked.
    private static func checkPinned(_ trust: SecTrust, pinned: [UInt8], queue: DispatchQueue, trustFailure: TrustFailure,
                                    complete: @escaping (Bool) -> Void) {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first else {
            trustFailure.record("The server sent no certificate to compare with the pinned one.")
            complete(false)
            return
        }
        guard [UInt8](SecCertificateCopyData(leaf) as Data) == pinned else {
            trustFailure.record("The server’s certificate isn’t the one pinned in the connection’s settings. If the server has a new certificate, pin that one.")
            complete(false)
            return
        }
        var dated: SecTrust?
        guard SecTrustCreateWithCertificates(leaf, SecPolicyCreateBasicX509(), &dated) == errSecSuccess, let dated else {
            complete(true)
            return
        }
        SecTrustSetAnchorCertificates(dated, [leaf] as CFArray)
        SecTrustSetAnchorCertificatesOnly(dated, true)
        let status = SecTrustEvaluateAsyncWithError(dated, queue) { _, trusted, error in
            if !trusted {
                let code = error.map { OSStatus(truncatingIfNeeded: CFErrorGetCode($0)) } ?? 0
                if code == errSecCertificateExpired {
                    trustFailure.record("The pinned server certificate has expired. Pin the server’s new certificate.")
                } else if code == errSecCertificateNotValidYet {
                    trustFailure.record("The pinned server certificate isn’t valid yet. Check the Mac’s date and time.")
                } else {
                    // Only the dates matter for a pinned certificate.
                    complete(true)
                    return
                }
            }
            complete(trusted)
        }
        if status != errSecSuccess { complete(true) }
    }
}
