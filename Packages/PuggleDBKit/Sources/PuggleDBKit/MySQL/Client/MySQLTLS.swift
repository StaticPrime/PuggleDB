import Foundation
import Network
import Security

/// How a profile’s TLS mode and certificate authorities turn into what each connection asks for, read once per
/// session:
///
/// - Disabled never sends an SSLRequest. Preferred asks for TLS when the server offers it and goes on without it only
///   when the server offers none; a failed handshake still fails. Required, Verify CA and Verify Identity fail when the
///   server offers no TLS.
/// - Preferred and Required don’t check the certificate. Verify CA checks that a trusted authority signed it and that
///   it’s in date, as MySQL’s own VERIFY_CA does; Verify Identity also checks that it names the host connected to, in
///   its subject alternative names (never its common name, which macOS doesn’t trust for names). Neither applies the
///   rules macOS adds for web servers’ certificates (at most 825 days, a server-authentication purpose), which a fresh
///   MySQL install’s own certificates don’t meet: they last ten years (`MySQLCertificateCheck`).
/// - The authorities are the Amazon RDS roots built into PuggleDB, the Mac’s, or one copied into the profile; a client
///   certificate is presented when the profile’s TLS settings use one. TLS is 1.2 or later.
/// - No connection resumes another’s TLS session, whatever its mode. Network.framework keeps TLS 1.2 sessions for the whole
///   process, by server name, and doesn’t check the certificate of a connection that resumes one, so a session made
///   without checks (or under other authorities, or with a client certificate) would let the next connection to that name
///   skip its own.
struct MySQLTLSPlan: Sendable {
    let mode: MySQLTLSMode
    let authorities: MySQLCertificateAuthorities
    /// The certificate checks and identity, read once; nil for Disabled.
    let options: TLSOptions?
    /// The newest TLS version offered; nil for the newest the Mac has. Tests use it to try TLS 1.2 against servers that
    /// also offer 1.3.
    var maximumVersion: tls_protocol_version_t?
    /// A MariaDB connection that checks the certificate against the Mac’s authorities: a self-signed certificate they
    /// refuse waits for the password’s proof after signing in (`MariaDBCertificateProof`).
    var provesWithPassword = false

    /// Throws `DatabaseError.configuration` for an unreadable CA or client certificate.
    init(profile: MySQLProfile, secrets: ConnectionSecrets, maximumVersion: tls_protocol_version_t? = nil) throws(DatabaseError) {
        mode = profile.tlsMode
        authorities = profile.certificateAuthorities
        self.maximumVersion = maximumVersion
        provesWithPassword = profile.kind == .mariaDB && profile.tlsMode.verifiesCertificate && profile.certificateAuthorities == .system
        guard mode != .disabled else {
            options = nil
            return
        }
        var authority: CACertificate?
        if mode.verifiesCertificate {
            switch profile.certificateAuthorities {
            case .amazonRDS:
                authority = AmazonRDSCertificates.bundle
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

    /// Network.framework’s TLS for a connection that names `host`: TLS 1.2 or later (up to `maximumVersion`), the name
    /// sent with SNI unless it’s an IP address, the client certificate when there is one, no resumed sessions, and the
    /// mode’s certificate checks, whose refusal goes to `trustFailure` as a sentence; `checked` is set once they’ve passed.
    /// Nil for Disabled.
    ///
    /// With `pending` (a MariaDB connection, `provesWithPassword`), a self-signed certificate the check refuses is let
    /// through and kept there with the refusal, for the password to prove.
    func networkOptions(host: String, queue: DispatchQueue, trustFailure: TrustFailure, checked: LockedValue<Bool> = LockedValue(false),
                        pending: LockedValue<MariaDBPendingCertificate?>? = nil) -> NWProtocolTLS.Options? {
        guard let options else { return nil }
        let tls = NWProtocolTLS.Options()
        let security = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(security, .TLSv12)
        if let maximumVersion {
            sec_protocol_options_set_max_tls_protocol_version(security, maximumVersion)
        }
        sec_protocol_options_set_tls_resumption_enabled(security, false)
        sec_protocol_options_set_tls_tickets_enabled(security, false)
        if !NetworkTransport.isIPAddress(host) {
            sec_protocol_options_set_tls_server_name(security, host)
        }
        if let identity = options.clientIdentity, let secIdentity = sec_identity_create(identity.identity) {
            sec_protocol_options_set_local_identity(security, secIdentity)
        }
        guard mode.verifiesCertificate else {
            sec_protocol_options_set_verify_block(security, { _, _, complete in complete(true) }, queue)
            return tls
        }
        let check = MySQLCertificateCheck(host: host, verifiesName: mode.verifiesHostName, anchors: options.trustedCertificates,
                                          pending: provesWithPassword ? pending : nil)
        sec_protocol_options_set_verify_block(security, { _, trustReference, complete in
            check.evaluate(sec_trust_copy_ref(trustReference).takeRetainedValue(), queue: queue, failure: trustFailure) { passed in
                if passed { checked.set(true) }
                complete(passed)
            }
        }, queue)
        return tls
    }

    /// What else a refused password (1045) may mean: MySQL refuses an account that requires TLS or a client certificate
    /// (`REQUIRE SSL`, `X509`, `SUBJECT`, `ISSUER`) with the same error as a wrong password. Advice for TLS turned off,
    /// and for a client certificate that was presented; nil otherwise.
    func refusedPasswordAdvice(usedTLS: Bool) -> String? {
        if mode == .disabled { return "If the account requires TLS (REQUIRE SSL or X509), choose a TLS mode other than Disabled." }
        if usedTLS, options?.clientIdentity != nil {
            return "If it requires a particular client certificate (REQUIRE SUBJECT or ISSUER), check that it’s the one in the TLS settings."
        }
        return nil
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

// MARK: Checking the server’s certificate

/// Verify CA’s and Verify Identity’s checks of the server’s certificate, as MySQL’s own modes define them: the chain
/// must lead to a trusted authority (the profile’s, or the Mac’s) and be in date, a certificate that lists its purposes
/// must list a server’s, and for Verify Identity it must list the host connected to among its subject alternative names.
///
/// macOS’s TLS policy for web servers isn’t applied: it also refuses certificates valid for more than 825 days, and
/// ones without a server-authentication purpose, which is what MySQL makes for itself when it’s installed (ten years,
/// no names, no purpose), so Verify CA with a server’s own `ca.pem` could never connect under it.
struct MySQLCertificateCheck: Sendable {
    /// The name the connection was opened for: what Verify Identity checks, even through a tunnel or a host map.
    let host: String
    let verifiesName: Bool
    /// The only authorities trusted, or nil for the Mac’s.
    let anchors: CertificateList?
    /// Where a MariaDB connection keeps a self-signed certificate the check refused, for the password to prove; nil
    /// elsewhere.
    var pending: LockedValue<MariaDBPendingCertificate?>?

    /// Evaluates the server’s chain and, for Verify Identity, its names, then calls `complete` with whether to go on.
    /// A refusal’s sentence is recorded in `failure` first.
    func evaluate(_ trust: SecTrust, queue: DispatchQueue, failure: TrustFailure, complete: @escaping sec_protocol_verify_complete_t) {
        SecTrustSetPolicies(trust, SecPolicyCreateBasicX509())
        if let anchors {
            SecTrustSetAnchorCertificates(trust, anchors.certificates as CFArray)
            SecTrustSetAnchorCertificatesOnly(trust, true)
        }
        let host = host
        let verifiesName = verifiesName
        let hasCustomCA = anchors != nil
        let pending = pending
        let status = SecTrustEvaluateAsyncWithError(trust, queue) { trust, trusted, error in
            guard trusted else {
                let refusal = TrustFailure.message(for: error, host: host, hasCustomCA: hasCustomCA, wording: .mySQL)
                if let pending, let certificate = MariaDBCertificateProof.selfSigned(trust) {
                    pending.set(MariaDBPendingCertificate(certificate: certificate, refusal: refusal))
                    complete(true)
                    return
                }
                failure.record(refusal)
                complete(false)
                return
            }
            let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first.map { [UInt8](SecCertificateCopyData($0) as Data) }
            guard let leaf, (try? Self.isForServers(der: leaf)) == true else {
                failure.record(Self.purposeRefusal)
                complete(false)
                return
            }
            if verifiesName {
                guard let names = try? MySQLCertificateNames(der: leaf), names.matches(host) else {
                    failure.record(Self.nameRefusal(host: host))
                    complete(false)
                    return
                }
            }
            complete(true)
        }
        if status != errSecSuccess {
            failure.record("The server’s certificate couldn’t be checked (\(status)).")
            complete(false)
        }
    }

    /// Whether a DER certificate may be a server’s: its extended key usage lists server authentication or any purpose, or it
    /// has none (as MySQL’s own certificates don’t). Otherwise anyone with a client certificate the same authority signed,
    /// which accounts with `REQUIRE X509` have, could pose as the server. Throws when the certificate can’t be read.
    static func isForServers(der: [UInt8]) throws -> Bool {
        guard let usage = try MySQLCertificateExtensions.values(of: MySQLCertificateExtensions.extendedKeyUsage, in: der).first else { return true }
        return try DERReader.single(usage).children().contains { purpose in
            let identifier = try purpose.objectIdentifier()
            return identifier == MySQLCertificateExtensions.serverAuthentication || identifier == MySQLCertificateExtensions.anyPurpose
        }
    }

    /// The sentence for a certificate that isn’t for servers.
    static let purposeRefusal = "The server’s certificate isn’t trusted: the purposes it’s issued for (its extended key usage) don’t include a server’s. It may be a client’s certificate, which someone posing as the server could have."

    /// The sentence for a certificate that doesn’t list `host`, which suggests Verify CA.
    static func nameRefusal(host: String) -> String {
        TrustFailure.message(for: CFErrorCreate(nil, kCFErrorDomainOSStatus, CFIndex(errSecHostNameMismatch), nil), host: host, hasCustomCA: true,
                             wording: .mySQL)
    }
}

/// Reads the extensions of a DER certificate (X.509 version 3).
enum MySQLCertificateExtensions {
    /// subjectAltName’s and extendedKeyUsage’s object identifiers.
    static let subjectAltName = "2.5.29.17"
    static let extendedKeyUsage = "2.5.29.37"
    /// Purposes an extended key usage lists: TLS server authentication, and any purpose.
    static let serverAuthentication = "1.3.6.1.5.5.7.3.1"
    static let anyPurpose = "2.5.29.37.0"

    /// The values of the extensions called `identifier`, as their own DER; none when the certificate has none. Throws when
    /// the certificate can’t be read.
    static func values(of identifier: String, in der: [UInt8]) throws -> [[UInt8]] {
        let certificate = try DERReader.single(der).children()
        guard let tbs = certificate.first, tbs.tag == DERElement.sequence else { throw SSHWireError("a certificate was expected") }
        var values: [[UInt8]] = []
        for field in try tbs.children() where field.tag == DERElement.contextSpecific(3) {
            for item in try DERReader.single(field.contents).children() {
                let parts = try item.children()
                guard parts.count >= 2, (try? parts[0].objectIdentifier()) == identifier, let value = parts.last,
                      value.tag == DERElement.octetString else { continue }
                values.append(value.contents)
            }
        }
        return values
    }
}

/// The names a certificate is issued for, from its subject alternative names: DNS names (perhaps with a wildcard as
/// their first label) and IP addresses. Its common name isn’t one of them.
struct MySQLCertificateNames: Hashable, Sendable {
    var dnsNames: [String]
    /// Each 4 bytes (IPv4) or 16 (IPv6).
    var ipAddresses: [[UInt8]]

    init(dnsNames: [String] = [], ipAddresses: [[UInt8]] = []) {
        self.dnsNames = dnsNames
        self.ipAddresses = ipAddresses
    }

    /// The names in a DER certificate: its subjectAltName extension’s dNSName and iPAddress entries; none when it has
    /// no such extension. DNS names are ASCII; one that isn’t is left out. Throws when the certificate can’t be read.
    init(der: [UInt8]) throws {
        self.init()
        for value in try MySQLCertificateExtensions.values(of: MySQLCertificateExtensions.subjectAltName, in: der) {
            for name in try DERReader.single(value).children() {
                switch name.tag {
                case Self.dnsNameTag where name.contents.allSatisfy({ $0 < 0x80 }): dnsNames.append(String(decoding: name.contents, as: UTF8.self))
                case Self.ipAddressTag: ipAddresses.append(name.contents)
                default: continue
                }
            }
        }
    }

    /// GeneralName’s `[2] dNSName` and `[7] iPAddress`, both primitive.
    static let dnsNameTag: UInt8 = 0x82
    static let ipAddressTag: UInt8 = 0x87

    /// Whether `host` is one of the names: an IP address (bracketed or not) only as an iPAddress entry, a host name as a
    /// dNSName in any case, with or without a closing dot, where `*.example.com` stands for one whole first label. Names
    /// compare byte for byte, so only ASCII ones match (an international name is ASCII in certificates, `xn--…`).
    func matches(_ host: String) -> Bool {
        var name = host.trimmingCharacters(in: .whitespaces)
        if name.hasPrefix("["), name.hasSuffix("]") { name = String(name.dropFirst().dropLast()) }
        if let address = IPv4Address(name), name.contains(".") { return ipAddresses.contains(Array(address.rawValue)) }
        if let address = IPv6Address(name), name.contains(":") { return ipAddresses.contains(Array(address.rawValue)) }
        let target = Self.normalized(name)
        guard let target, !target.isEmpty else { return false }
        return dnsNames.contains { Self.normalized($0).map { Self.matches(pattern: $0, host: target) } ?? false }
    }

    /// An ASCII name in lower case, without a closing dot; nil for any other.
    private static func normalized(_ name: String) -> String? {
        guard name.utf8.allSatisfy({ $0 < 0x80 }) else { return nil }
        let lower = name.lowercased()
        return lower.hasSuffix(".") ? String(lower.dropLast()) : lower
    }

    /// Whether a normalized dNSName matches a normalized host name: equal, or a wildcard for the host’s first label
    /// over at least two more labels (`*.example.com`, never `*.com`).
    private static func matches(pattern: String, host: String) -> Bool {
        if pattern == host { return true }
        guard pattern.hasPrefix("*."), let dot = host.firstIndex(of: ".") else { return false }
        let suffix = pattern.dropFirst(2)
        guard suffix.contains("."), !suffix.contains("*"), dot != host.startIndex else { return false }
        return host[host.index(after: dot)...] == suffix
    }
}
