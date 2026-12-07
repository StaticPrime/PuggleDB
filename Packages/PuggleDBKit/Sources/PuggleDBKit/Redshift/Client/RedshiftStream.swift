import Foundation

/// Opens a Redshift session's streams on PostgreSQL's transport: directly, through the profile's proxy, or through its
/// SSH tunnel (the proxy then carries the SSH connection instead). TCP keepalives are the profile's.
///
/// While test host names are mapped (`NetworkHostOverrides`), a mapped endpoint's connections go to its local address
/// without the proxy, and an unmapped name under AWS's domains is refused; TLS still sends and checks the name the
/// person typed, and errors name it too.
struct RedshiftStreamOpener: Sendable {
    var proxy: ProxyOptions?
    var tunnel: SSHTunnel?
    /// Seconds an idle connection waits before keepalives start; 0 for none, nil for PuggleDB's default.
    var keepaliveIdleSeconds: Int?

    /// What errors call the server.
    static let serverName = "an Amazon Redshift server"

    /// The keepalive setting for a profile: none when it turns them off.
    static func keepalive(of profile: RedshiftProfile) -> Int? {
        profile.usesKeepalives ? profile.keepaliveIdleSeconds.map { max($0, 1) } : 0
    }

    /// A stream to `host:port`, with TLS as `tls` asks. Throws as `PGNetworkStream.open` does, and
    /// `DatabaseError.configuration` for a test host name that isn't mapped.
    func open(host: String, port: Int, tls: PGTLSRequest?, timeout: Duration?) async throws -> any PGByteStream {
        if let refusal = NetworkHostOverrides.refusal(for: host) {
            throw DatabaseError.configuration(message: refusal)
        }
        let target = NetworkHostOverrides.lookup(host, port: port) ?? (host, port)
        var options = PGStreamOptions(connectTimeout: timeout, tls: tls, proxy: proxy)
        options.tlsHost = host
        options.place = HostAddress(host: host, port: port).displayString
        options.keepaliveIdleSeconds = keepaliveIdleSeconds
        options.serverName = Self.serverName
        guard let tunnel else {
            if target.host != host || target.port != port { options.proxy = nil }
            return try await PGNetworkStream.open(host: target.host, port: target.port, options: options)
        }
        options.proxy = nil
        let tunneled = options
        let stream = try await tunnel.forward(to: HostAddress(host: target.host, port: target.port), within: timeout) { forward in
            var forwarded = tunneled
            forwarded.localForward = forward
            return try await PGNetworkStream.open(host: target.host, port: target.port, options: forwarded)
        }
        return PGTunneledStream(stream, tunnel: tunnel)
    }
}

/// How a profile's SSL mode turns into connection attempts, with its CA certificate read once. Redshift's TLS offers no
/// application protocol (ALPN), as its own clients' doesn't.
struct RedshiftTLSPlan: Sendable {
    let mode: PostgresSSLMode
    /// The certificate check the mode asks for, with the profile's CA certificate; nil for `disable`.
    let options: TLSOptions?
    /// The sign-in sends a token, which goes only over TLS, so `prefer` doesn't go on without it.
    let signInNeedsTLS: Bool

    /// - require, prefer and allow encrypt without checking the certificate; verify-ca checks that the profile's CA
    ///   certificate (or one the Mac trusts) signed it; verify-full checks the host name too.
    /// Throws `DatabaseError.configuration` for an unreadable CA certificate.
    init(profile: RedshiftProfile, secrets: ConnectionSecrets) throws(DatabaseError) {
        mode = profile.sslMode
        signInNeedsTLS = Self.signInSendsToken(profile.authentication)
        guard mode != .disable else {
            options = nil
            return
        }
        let settings = TLSSettings(
            isEnabled: true,
            caCertificate: profile.tls.caCertificate,
            allowsInvalidCertificates: mode != .verifyCA && mode != .verifyFull,
            allowsInvalidHostnames: mode != .verifyFull
        )
        options = try TLSOptions(settings: settings, secrets: secrets)
    }

    /// Whether a sign-in method sends an identity provider's token to Redshift.
    static func signInSendsToken(_ authentication: RedshiftAuthentication) -> Bool {
        switch authentication {
        case .identityProviderToken: true
        case .browserSSO(let settings): !settings.signsInThroughIAM
        case .password, .secretsManager, .iam: false
        }
    }

    /// The first attempt: TLS for every mode but disable and allow.
    var first: PGTLSRequest? {
        switch mode {
        case .disable, .allow: nil
        case .prefer: request(isRequired: false)
        case .require, .verifyCA, .verifyFull: request(isRequired: true)
        }
    }

    /// TLS that must be used: allow's second attempt.
    var required: PGTLSRequest? { request(isRequired: true) }

    private func request(isRequired: Bool) -> PGTLSRequest? {
        options.map { PGTLSRequest(isRequired: isRequired, options: $0, signInNeedsTLS: signInNeedsTLS, applicationProtocols: []) }
    }
}
