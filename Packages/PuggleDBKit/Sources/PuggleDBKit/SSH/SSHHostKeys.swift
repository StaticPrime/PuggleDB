import CryptoKit
import Foundation

/// An SSH server's host key: what proves the server is the one it was before.
public struct SSHHostKey: Hashable, Sendable, Codable {
    /// "ssh-ed25519", "ecdsa-sha2-nistp256", "rsa-sha2-512"…
    public var algorithm: String
    /// The key as the server sends it (its SSH wire encoding).
    public var data: Data

    public init(algorithm: String, data: Data) {
        self.algorithm = algorithm
        self.data = data
    }

    /// "SHA256:…": the key's SHA-256 in unpadded base64, as SSH clients show it.
    public var fingerprint: String {
        let digest = Data(SHA256.hash(data: data)).base64EncodedString()
        return "SHA256:" + digest.trimmingCharacters(in: CharacterSet(charactersIn: "="))
    }
}

/// Decides whether to trust an SSH server's host key: one seen before for that host is trusted again; a new one, or
/// one that changed, is the person's call. The app keeps the keys it trusted.
public protocol SSHHostKeyVerifier: Sendable {
    /// Whether to go on connecting to `host:port`, which presented `key`.
    func verify(_ key: SSHHostKey, host: String, port: Int) async -> Bool
}
