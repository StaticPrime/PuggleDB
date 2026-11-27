/// How the app reaches the hosts. SSH tunnels may come later as a new case, so a profile that
/// uses one fails to decode in this version instead of connecting directly.
public enum Transport: String, Hashable, Sendable, Codable {
    case direct
}

/// The kinds of secret a profile can have in the keychain, keyed by (profile ID, kind).
public enum SecretKind: String, Hashable, Sendable, Codable, CaseIterable {
    /// The SCRAM or LDAP password.
    case password
    /// The TLS client certificate and its private key, as a PKCS #12 (.p12) file's bytes.
    case clientCertificate
    /// The password that opens the client certificate.
    case clientCertificatePassword
}
