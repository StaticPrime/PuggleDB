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

    /// Saves every secret in `secrets`, removing the kinds it doesn't have, as one change (`replaceSecrets`).
    public func setSecrets(_ secrets: ConnectionSecrets, for connection: ConnectionProfile.ID) async throws {
        try await replaceSecrets(secrets, keeping: [], for: connection)
    }

    /// Saves a connection's secrets as one change: the kinds `secrets` has are stored, and the others are removed, but
    /// for those in `keeping`, which stay as they are. What's there is read first, and nothing already there is written
    /// again. New secrets are written before old ones are removed, and those that couldn't be read come last, since they
    /// can't be put back. When the store refuses one, those it changed before are put back as they were, and
    /// `SecretsNotSaved` says which it refused (and any it couldn't put back): the connection keeps the secrets it had.
    public func replaceSecrets(_ secrets: ConnectionSecrets, keeping: Set<SecretKind> = [], for connection: ConnectionProfile.ID) async throws {
        var changes: [SecretChange] = []
        for kind in SecretKind.allCases where secrets[kind] != nil || !keeping.contains(kind) {
            let new = secrets[kind]
            do {
                let old = try await secret(kind, for: connection)
                if old != new { changes.append(SecretChange(kind: kind, new: new, before: .known(old))) }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                changes.append(SecretChange(kind: kind, new: new, before: .unknown))
            }
        }
        changes = changes.filter { $0.canBePutBack && $0.new != nil } + changes.filter { $0.canBePutBack && $0.new == nil }
            + changes.filter { !$0.canBePutBack && $0.new != nil } + changes.filter { !$0.canBePutBack && $0.new == nil }
        var done: [SecretChange] = []
        for change in changes {
            do {
                try await setSecret(change.new, change.kind, for: connection)
                done.append(change)
            } catch {
                var notPutBack: [SecretKind] = []
                for applied in done.reversed() {
                    guard case .known(let old) = applied.before else {
                        notPutBack.append(applied.kind)
                        continue
                    }
                    do {
                        try await setSecret(old, applied.kind, for: connection)
                    } catch {
                        notPutBack.append(applied.kind)
                    }
                }
                if error is CancellationError { throw error }
                throw SecretsNotSaved(kind: change.kind, removing: change.new == nil, reason: error,
                                      notPutBack: SecretKind.allCases.filter(notPutBack.contains))
            }
        }
    }

    /// Gives a copy of a connection the same secrets.
    public func copySecrets(from source: ConnectionProfile.ID, to target: ConnectionProfile.ID) async throws {
        try await setSecrets(try await secrets(for: source), for: target)
    }
}

/// One kind of secret a save changes: what it becomes (nil to remove it), and what it was.
private struct SecretChange {
    enum Before {
        /// It was this (nil when there was none).
        case known(Data?)
        /// It couldn't be read.
        case unknown
    }

    var kind: SecretKind
    var new: Data?
    var before: Before

    var canBePutBack: Bool {
        if case .known = before { true } else { false }
    }
}

/// A connection's secrets that weren't saved because the store (the keychain) refused one: which it refused and why,
/// and those it had already changed and couldn't put back as they were (none, unless it refused that too). The others
/// are as they were.
public struct SecretsNotSaved: Error, LocalizedError {
    /// The secret the store refused to save, or to remove.
    public var kind: SecretKind
    /// Whether it was to be removed.
    public var removing: Bool
    /// The store's own error.
    public var reason: any Error
    /// The secrets it had already saved or removed and couldn't put back.
    public var notPutBack: [SecretKind]

    public init(kind: SecretKind, removing: Bool, reason: any Error, notPutBack: [SecretKind] = []) {
        self.kind = kind
        self.removing = removing
        self.reason = reason
        self.notPutBack = notPutBack
    }

    public var errorDescription: String? {
        let why: String
        if let keychain = reason as? KeychainError {
            why = "\(keychain.systemMessage) (\(keychain.status))."
        } else {
            let text = (reason as? LocalizedError)?.errorDescription ?? reason.localizedDescription
            why = text.hasSuffix(".") || text.hasSuffix("?") || text.hasSuffix("!") ? text : text + "."
        }
        var text = removing ? "Couldn’t remove \(kind.ownName) from the keychain: \(why)" : "Couldn’t save \(kind.ownName) in the keychain: \(why)"
        if notPutBack.isEmpty {
            text += " Nothing was saved: the connection keeps the passwords and keys it had."
        } else {
            let names = notPutBack.map(\.plainName)
            let list = names.count == 1 ? names[0] : names.dropLast().joined(separator: ", ") + " and " + names[names.count - 1]
            text += " Its \(list) \(names.count == 1 ? "was" : "were") changed already and couldn’t be put back; the others are as they were."
        }
        return text
    }
}

extension SecretKind {
    /// What a sentence calls a connection's secret of this kind: "the connection’s SSH password".
    var ownName: String {
        switch self {
        case .clientCertificatePassword: "the client certificate’s password"
        case .sshPrivateKeyPassphrase: "the SSH private key’s passphrase"
        case .sentinelPassword: "the sentinels’ password"
        case .privateKeyPassphrase: "the private key’s passphrase"
        default: "the connection’s " + plainName
        }
    }

    /// The secret's own name, in a list: "SSH password".
    var plainName: String {
        switch self {
        case .password: "password"
        case .clientCertificate: "client certificate"
        case .clientCertificatePassword: "client certificate’s password"
        case .sshPassword: "SSH password"
        case .sshPrivateKey: "SSH private key"
        case .sshPrivateKeyPassphrase: "SSH private key’s passphrase"
        case .proxyPassword: "proxy password"
        case .awsSessionToken: "AWS session token"
        case .sentinelPassword: "sentinels’ password"
        case .clientSecret: "client secret"
        case .awsSecretAccessKey: "AWS secret access key"
        case .privateKey: "private key"
        case .privateKeyPassphrase: "private key’s passphrase"
        case .programmaticAccessToken: "programmatic access token"
        case .mfaToken: "MFA token"
        case .idToken: "single sign-on token"
        case .oauthRefreshToken: "OAuth refresh token"
        }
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
            case .privateKey: privateKey
            case .privateKeyPassphrase: privateKeyPassphrase.map { Data($0.utf8) }
            case .programmaticAccessToken: programmaticAccessToken.map { Data($0.utf8) }
            case .mfaToken: mfaToken.map { Data($0.utf8) }
            case .idToken: idToken.map { Data($0.utf8) }
            case .oauthRefreshToken: oauthRefreshToken.map { Data($0.utf8) }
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
            case .privateKey: privateKey = newValue
            case .privateKeyPassphrase: privateKeyPassphrase = text
            case .programmaticAccessToken: programmaticAccessToken = text
            case .mfaToken: mfaToken = text
            case .idToken: idToken = text
            case .oauthRefreshToken: oauthRefreshToken = text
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
        return "Couldn’t \(verb) the connection’s password in the keychain: \(systemMessage) (\(status))."
    }

    /// What the system says the status means.
    var systemMessage: String {
        (SecCopyErrorMessageString(status, nil) as String?) ?? "unknown error"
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
