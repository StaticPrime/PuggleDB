import Foundation
import Security

/// Where connections' secrets are kept: passwords and client certificates never go in the connections file.
public protocol SecretStore: Sendable {
    /// The secret, or nil if there's none.
    func secret(_ kind: SecretKind, for connection: ConnectionProfile.ID) async throws -> Data?
    /// Saves the secret, or removes it when it's nil.
    func setSecret(_ secret: Data?, _ kind: SecretKind, for connection: ConnectionProfile.ID) async throws
    /// Removes every secret a connection has.
    func deleteSecrets(for connection: ConnectionProfile.ID) async throws
}

extension SecretStore {
    /// Every secret a connection needs to connect.
    public func secrets(for connection: ConnectionProfile.ID) async throws -> ConnectionSecrets {
        var secrets = ConnectionSecrets()
        for kind in SecretKind.allCases {
            guard let data = try await secret(kind, for: connection) else { continue }
            secrets[kind] = data
        }
        return secrets
    }

    /// Saves every secret in `secrets`, removing the kinds it doesn't have.
    public func setSecrets(_ secrets: ConnectionSecrets, for connection: ConnectionProfile.ID) async throws {
        for kind in SecretKind.allCases {
            try await setSecret(secrets[kind], kind, for: connection)
        }
    }

    /// Gives a copy of a connection the same secrets.
    public func copySecrets(from source: ConnectionProfile.ID, to target: ConnectionProfile.ID) async throws {
        try await setSecrets(try await secrets(for: source), for: target)
    }
}

extension ConnectionSecrets {
    /// The secret of one kind, as the keychain stores it (text as UTF-8).
    public subscript(kind: SecretKind) -> Data? {
        get {
            switch kind {
            case .password: password.map { Data($0.utf8) }
            case .clientCertificate: clientCertificate
            case .clientCertificatePassword: clientCertificatePassword.map { Data($0.utf8) }
            case .sshPassword: sshPassword.map { Data($0.utf8) }
            case .sshPrivateKey: sshPrivateKey
            case .sshPrivateKeyPassphrase: sshPrivateKeyPassphrase.map { Data($0.utf8) }
            case .proxyPassword: proxyPassword.map { Data($0.utf8) }
            case .awsSessionToken: awsSessionToken.map { Data($0.utf8) }
            case .sentinelPassword: sentinelPassword.map { Data($0.utf8) }
            case .clientSecret: clientSecret.map { Data($0.utf8) }
            case .awsSecretAccessKey: awsSecretAccessKey.map { Data($0.utf8) }
            }
        }
        set {
            let text = newValue.map { String(decoding: $0, as: UTF8.self) }
            switch kind {
            case .password: password = text
            case .clientCertificate: clientCertificate = newValue
            case .clientCertificatePassword: clientCertificatePassword = text
            case .sshPassword: sshPassword = text
            case .sshPrivateKey: sshPrivateKey = newValue
            case .sshPrivateKeyPassphrase: sshPrivateKeyPassphrase = text
            case .proxyPassword: proxyPassword = text
            case .awsSessionToken: awsSessionToken = text
            case .sentinelPassword: sentinelPassword = text
            case .clientSecret: clientSecret = text
            case .awsSecretAccessKey: awsSecretAccessKey = text
            }
        }
    }
}

/// The keychain: one generic-password item per connection and kind of secret. Keychain calls can wait on a permission
/// prompt, so they run off the caller's actor.
public struct KeychainSecretStore: SecretStore {
    private let service: String

    /// - Parameter service: the items' service name, such as "com.pugglesoft.PuggleDB.connections".
    public init(service: String) {
        self.service = service
    }

    /// The item's account: the connection's ID and the kind, so each secret is its own item.
    static func account(_ kind: SecretKind, for connection: ConnectionProfile.ID) -> String {
        connection.description + "/" + kind.rawValue
    }

    public func secret(_ kind: SecretKind, for connection: ConnectionProfile.ID) async throws -> Data? {
        let service = service
        return try await Task.detached(priority: .userInitiated) {
            var query = Self.query(service: service, account: Self.account(kind, for: connection))
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            switch status {
            case errSecSuccess: return result as? Data
            case errSecItemNotFound: return nil
            default: throw KeychainError(operation: .read, status: status)
            }
        }.value
    }

    public func setSecret(_ secret: Data?, _ kind: SecretKind, for connection: ConnectionProfile.ID) async throws {
        let service = service
        try await Task.detached(priority: .userInitiated) {
            let query = Self.query(service: service, account: Self.account(kind, for: connection))
            guard let secret else {
                let status = SecItemDelete(query as CFDictionary)
                guard status == errSecSuccess || status == errSecItemNotFound else {
                    throw KeychainError(operation: .delete, status: status)
                }
                return
            }
            let attributes: [String: Any] = [kSecValueData as String: secret,
                                             kSecAttrLabel as String: "PuggleDB connection \(kind.rawValue)"]
            var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
            if status == errSecItemNotFound {
                status = SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil)
            }
            guard status == errSecSuccess else { throw KeychainError(operation: .write, status: status) }
        }.value
    }

    public func deleteSecrets(for connection: ConnectionProfile.ID) async throws {
        for kind in SecretKind.allCases {
            try await setSecret(nil, kind, for: connection)
        }
    }

    private static func query(service: String, account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }
}

/// A keychain call that failed, with the system's explanation.
public struct KeychainError: Error, Hashable, LocalizedError {
    public enum Operation: String, Sendable {
        case read, write, delete
    }

    public var operation: Operation
    public var status: Int32

    public var errorDescription: String? {
        let verb = switch operation {
        case .read: "read"
        case .write: "save"
        case .delete: "delete"
        }
        let message = (SecCopyErrorMessageString(status, nil) as String?) ?? "unknown error"
        return "Couldn’t \(verb) the connection’s password in the keychain: \(message) (\(status))."
    }
}

/// Secrets kept in memory only: for sample runs, the self-test and tests, which must never touch the keychain.
public actor MemorySecretStore: SecretStore {
    private var items: [String: Data] = [:]

    public init() {}

    public func secret(_ kind: SecretKind, for connection: ConnectionProfile.ID) -> Data? {
        items[KeychainSecretStore.account(kind, for: connection)]
    }

    public func setSecret(_ secret: Data?, _ kind: SecretKind, for connection: ConnectionProfile.ID) {
        items[KeychainSecretStore.account(kind, for: connection)] = secret
    }

    public func deleteSecrets(for connection: ConnectionProfile.ID) {
        for kind in SecretKind.allCases { items[KeychainSecretStore.account(kind, for: connection)] = nil }
    }
}
