import Foundation

/// What an SSH private key file holds, for the connection editor: whether it needs a passphrase, and once opened, the
/// key's type and fingerprint. Nothing of the key is kept.
public struct SSHPrivateKeyInfo: Hashable, Sendable {
    /// "ssh-ed25519", "ecdsa-sha2-nistp256", "ssh-rsa".
    public var keyType: String
    /// "Ed25519", "ECDSA P-256", "RSA 3072-bit".
    public var typeDescription: String
    /// The public key's "SHA256:…" fingerprint, as SSH servers log it when the key signs in.
    public var fingerprint: String

    /// Opens `keyFile` with `passphrase` (nil when it has none). Throws `DatabaseError.configuration` saying what's
    /// wrong: not a private key, a public key, a passphrase that's missing or wrong, or a key type PuggleDB can't use.
    public init(keyFile: Data, passphrase: String?) throws(DatabaseError) {
        let key: SSHPrivateKey
        do {
            key = try SSHKeyFile.privateKey(from: keyFile, passphrase: passphrase)
        } catch {
            throw .configuration(message: error.message)
        }
        let blob = key.publicKey.blob
        keyType = key.publicKey.keyType
        typeDescription = key.publicKey.typeDescription
        fingerprint = SSHHostKey(algorithm: keyType, data: Data(blob)).fingerprint
    }

    /// Whether `keyFile` needs a passphrase, or nil when it isn't a private key file PuggleDB reads.
    public static func needsPassphrase(_ keyFile: Data) -> Bool? {
        SSHKeyFile.isEncrypted(keyFile)
    }
}
