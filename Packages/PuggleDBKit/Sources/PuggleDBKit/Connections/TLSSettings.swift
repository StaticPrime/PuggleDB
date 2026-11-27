/// A profile's TLS options. Verification is on by default.
public struct TLSSettings: Hashable, Sendable, Codable {
    /// Nil means the default: on for SRV, off for a host list (`ConnectionProfile.usesTLS`).
    public var isEnabled: Bool?
    /// A CA certificate copied into the profile, so the sandboxed app never needs the file again.
    /// When set, it's the only certificate authority the connection trusts.
    public var caCertificate: CACertificate?
    /// Skips every certificate check, the host name's included; the editor shows a warning.
    public var allowsInvalidCertificates: Bool
    /// Accepts a trusted certificate issued for another host name (`tlsAllowInvalidHostnames`).
    public var allowsInvalidHostnames: Bool
    /// The connection presents a client certificate (for X.509 authentication, or a server that
    /// asks for one). The certificate itself is a secret (`SecretKind.clientCertificate`), never
    /// part of the profile or its connection string.
    public var usesClientCertificate: Bool

    public init(
        isEnabled: Bool? = nil,
        caCertificate: CACertificate? = nil,
        allowsInvalidCertificates: Bool = false,
        allowsInvalidHostnames: Bool = false,
        usesClientCertificate: Bool = false
    ) {
        self.isEnabled = isEnabled
        self.caCertificate = caCertificate
        self.allowsInvalidCertificates = allowsInvalidCertificates
        self.allowsInvalidHostnames = allowsInvalidHostnames
        self.usesClientCertificate = usesClientCertificate
    }

    private enum CodingKeys: String, CodingKey {
        case isEnabled, caCertificate, allowsInvalidCertificates, allowsInvalidHostnames, usesClientCertificate
    }

    /// Fields missing from older payloads decode with their defaults.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled)
        caCertificate = try container.decodeIfPresent(CACertificate.self, forKey: .caCertificate)
        allowsInvalidCertificates = try container.decodeIfPresent(Bool.self, forKey: .allowsInvalidCertificates) ?? false
        allowsInvalidHostnames = try container.decodeIfPresent(Bool.self, forKey: .allowsInvalidHostnames) ?? false
        usesClientCertificate = try container.decodeIfPresent(Bool.self, forKey: .usesClientCertificate) ?? false
    }
}

/// A PEM CA certificate and the name of the file it came from (shown in the TLS tab).
/// A CA certificate is public, so it may live in the profile.
public struct CACertificate: Hashable, Sendable, Codable {
    public var fileName: String
    public var pem: String

    public init(fileName: String, pem: String) {
        self.fileName = fileName
        self.pem = pem
    }
}
