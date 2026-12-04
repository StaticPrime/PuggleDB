import Foundation
import Security
import Testing
@testable import PuggleDBKit

/// Saving a connection's secrets as one change: when the keychain refuses part of a save, every secret the connection
/// had is still there, as it was.
@Suite("Secret stores: a save the keychain refuses part of", .timeLimit(.minutes(1)))
struct SecretStoreSaveTests {
    /// A made-up keychain, in memory: it can refuse to save, remove or read the kinds of secret it's told to, as a keychain
    /// whose owner says no to one of its questions does, and it remembers what it was asked to change.
    actor RefusingStore: SecretStore {
        private var items: [ConnectionProfile.ID: [SecretKind: Data]] = [:]
        private var refusesWriting: Set<SecretKind> = []
        private var refusesRemoving: Set<SecretKind> = []
        private var refusesReading: Set<SecretKind> = []
        /// The kinds it was asked to save or remove, in order, refused ones too.
        private(set) var changes: [SecretKind] = []

        static let refusal = DatabaseError.configuration(message: "The made-up keychain said no.")

        func refuse(writing: Set<SecretKind> = [], removing: Set<SecretKind> = [], reading: Set<SecretKind> = []) {
            refusesWriting = writing
            refusesRemoving = removing
            refusesReading = reading
        }

        /// What it holds for a connection, whether or not it can be read.
        func held(for connection: ConnectionProfile.ID = SecretStoreSaveTests.id) -> ConnectionSecrets {
            var secrets = ConnectionSecrets()
            for (kind, data) in items[connection] ?? [:] { secrets[kind] = data }
            return secrets
        }

        func secret(_ kind: SecretKind, for connection: ConnectionProfile.ID) throws -> Data? {
            if refusesReading.contains(kind) { throw Self.refusal }
            return items[connection]?[kind]
        }

        func setSecret(_ secret: Data?, _ kind: SecretKind, for connection: ConnectionProfile.ID) throws {
            changes.append(kind)
            if secret == nil ? refusesRemoving.contains(kind) : refusesWriting.contains(kind) { throw Self.refusal }
            items[connection, default: [:]][kind] = secret
        }

        func deleteSecrets(for connection: ConnectionProfile.ID) {
            items[connection] = nil
        }
    }

    static let id = ConnectionProfile.ID(UUID())
    /// What the connection has before each save: a password, a client certificate and an SSH password.
    static let before = ConnectionSecrets(password: "old password", clientCertificate: Data("old certificate".utf8), sshPassword: "old SSH password")

    /// A store holding `before`.
    private func store() async throws -> RefusingStore {
        let store = RefusingStore()
        try await store.setSecrets(Self.before, for: Self.id)
        return store
    }

    @Test("A write the keychain refuses leaves the secrets saved before it as they were: catches a save that had already replaced or removed them")
    func refusedWrite() async throws {
        let store = try await store()
        await store.refuse(writing: [.sshPassword])
        await #expect(throws: (any Error).self) {
            try await store.setSecrets(ConnectionSecrets(password: "new password", sshPassword: "new SSH password"), for: Self.id)
        }
        #expect(await store.held() == Self.before)
    }

    @Test("A removal the keychain refuses leaves the secrets changed before it as they were: catches a save that had already removed some")
    func refusedRemoval() async throws {
        let store = try await store()
        await store.refuse(removing: [.sshPassword])
        await #expect(throws: (any Error).self) { try await store.setSecrets(ConnectionSecrets(password: "new password"), for: Self.id) }
        #expect(await store.held() == Self.before)
    }

    @Test("A secret that can't be read is replaced only after every other change went through: catches one replaced that can't be put back")
    func unreadableReplacedLast() async throws {
        let store = try await store()
        await store.refuse(writing: [.sshPassword], reading: [.password])
        await #expect(throws: (any Error).self) {
            try await store.setSecrets(ConnectionSecrets(password: "new password", clientCertificate: Data("old certificate".utf8), sshPassword: "new SSH password"),
                                       for: Self.id)
        }
        #expect(await store.held() == Self.before)
    }

    @Test("The error names the secret refused and says nothing changed: catches a sentence that names a password for any secret, or says nothing of the rest")
    func refusalSaysSo() async throws {
        let store = try await store()
        await store.refuse(writing: [.clientCertificatePassword])
        do {
            try await store.setSecrets(ConnectionSecrets(password: "new password", clientCertificate: Data("new certificate".utf8), clientCertificatePassword: "p12"),
                                       for: Self.id)
            Issue.record("the refused save went through")
        } catch let error as SecretsNotSaved {
            #expect(error.kind == .clientCertificatePassword && !error.removing && error.notPutBack.isEmpty)
            #expect(error.errorDescription == "Couldn’t save the client certificate’s password in the keychain: The made-up keychain said no. "
                        + "Nothing was saved: the connection keeps the passwords and keys it had.")
        }
        #expect(await store.held() == Self.before)

        // The keychain's own refusal, in the system's words, for a removal.
        let keychain = SecretsNotSaved(kind: .sshPassword, removing: true, reason: KeychainError(operation: .delete, status: errSecInteractionNotAllowed))
        #expect(keychain.errorDescription?.hasPrefix("Couldn’t remove the connection’s SSH password from the keychain: ") == true)
        #expect(keychain.errorDescription?.hasSuffix("(\(errSecInteractionNotAllowed)). Nothing was saved: the connection keeps the passwords and keys it had.") == true)
    }

    @Test("Kept kinds stay as they are, unless given; others not given are removed: catches a kept secret removed, or a given one left")
    func keeping() async throws {
        let store = try await store()
        try await store.replaceSecrets(ConnectionSecrets(sshPassword: "new SSH password"), keeping: [.password, .sshPassword], for: Self.id)
        #expect(await store.held() == ConnectionSecrets(password: "old password", sshPassword: "new SSH password"))
    }

    @Test("Only what changes is written, new secrets before removals: catches every kind written again, each a question a keychain may ask")
    func writesOnlyChanges() async throws {
        let store = try await store()
        let before = await store.changes.count
        try await store.setSecrets(ConnectionSecrets(clientCertificate: Data("old certificate".utf8), sshPassword: "new SSH password"), for: Self.id)
        #expect(await Array(store.changes.dropFirst(before)) == [.sshPassword, .password])
        #expect(await store.held() == ConnectionSecrets(clientCertificate: Data("old certificate".utf8), sshPassword: "new SSH password"))
    }

    @Test("What couldn't be put back is said, by name: catches a sentence saying nothing changed when something did")
    func notPutBackSaid() async throws {
        let store = try await store()
        // Neither password can be read, so neither can be put back: the first is saved, and the second refused.
        await store.refuse(writing: [.sshPassword], reading: [.password, .sshPassword])
        do {
            try await store.setSecrets(ConnectionSecrets(password: "new password", clientCertificate: Data("old certificate".utf8), sshPassword: "new SSH password"),
                                       for: Self.id)
            Issue.record("the refused save went through")
        } catch let error as SecretsNotSaved {
            #expect(error.kind == .sshPassword && !error.removing && error.notPutBack == [.password])
            #expect(error.errorDescription == "Couldn’t save the connection’s SSH password in the keychain: The made-up keychain said no. "
                        + "Its password was changed already and couldn’t be put back; the others are as they were.")
        }
        #expect(await store.held() == ConnectionSecrets(password: "new password", clientCertificate: Data("old certificate".utf8), sshPassword: "old SSH password"))
    }

    @Test("A copy the keychain refuses part of leaves the copy without secrets: catches some left behind for a connection that was never saved")
    func refusedCopy() async throws {
        let store = try await store()
        let copy = ConnectionProfile.ID(UUID())
        await store.refuse(writing: [.sshPassword])
        await #expect(throws: SecretsNotSaved.self) { try await store.copySecrets(from: Self.id, to: copy) }
        #expect(await store.held(for: copy) == ConnectionSecrets())
        #expect(await store.held() == Self.before)
    }
}
