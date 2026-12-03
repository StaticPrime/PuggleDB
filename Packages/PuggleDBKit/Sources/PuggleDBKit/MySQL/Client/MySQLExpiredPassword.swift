import Foundation

// MARK: The refusal

/// A sign-in the server refused because the account’s password has expired: an administrator expired it (`PASSWORD
/// EXPIRE`, as for an account that must choose its own password first), or it’s older than its lifetime. MySQL sends it
/// only once the password itself was right.
///
/// `MySQLConnector.changeExpiredPassword` and `connect(_:secrets:changingPasswordTo:)` give the account a new password,
/// unless `obstacle` says why the connection can’t.
public struct MySQLPasswordExpired: LocalizedError, Hashable, Sendable {
    /// The account, as the connection signs in: "jane".
    public var user: String
    /// The server, as "host:port".
    public var server: String
    /// The connection the server refused was encrypted (TLS). The statement that sets a new password carries it as
    /// text, so without TLS anyone on the way to the server can read it.
    public var usedTLS: Bool
    /// Why the connection can’t give the account a new password, and what to do instead, in a sentence; nil when it can.
    public var obstacle: String?

    public init(user: String, server: String, usedTLS: Bool, obstacle: String? = nil) {
        self.user = user
        self.server = server
        self.usedTLS = usedTLS
        self.obstacle = obstacle
    }

    /// Whether the connection can give the account a new password.
    public var canChange: Bool { obstacle == nil }

    public var errorDescription: String? {
        "The password for \(user) on \(server) has expired. " + (obstacle ?? "Choose a new one to sign in.")
    }

    /// MySQL’s errors for an expired password: the sign-in refused (1862, ER_MUST_CHANGE_PASSWORD_LOGIN), and a statement
    /// refused on a server that lets such an account in to do nothing but change it (1820, ER_MUST_CHANGE_PASSWORD).
    static let codes: Set<Int> = [1820, 1862]
}

extension MySQLConnectionFactory {
    /// The refusal of an expired password, as the profile’s connections report it.
    func passwordExpired(usedTLS: Bool) -> MySQLPasswordExpired {
        MySQLPasswordExpired(user: signIn.userName ?? "", server: place, usedTLS: usedTLS,
                             obstacle: MySQLPasswordChange.obstacle(profile, user: signIn.userName ?? ""))
    }
}

// MARK: Changing it

extension MySQLConnector {
    /// Gives an account whose password has expired a new one: signs in with the expired password (`secrets.password`), as
    /// a client the server lets in to change it (`CLIENT_CAN_HANDLE_EXPIRED_PASSWORDS`), and runs `ALTER USER USER()
    /// IDENTIFIED BY …`, with the expired password too when the account must give it (`PASSWORD REQUIRE CURRENT`).
    /// Returns once the server has taken the new password, which PuggleDB doesn’t save: the caller keeps it in the
    /// keychain.
    ///
    /// Throws `DatabaseError` with a sentence (which never holds a password): `.configuration` when the server refused
    /// the new password (its password policy, 1819, or its password history, 3638) or the change, `.connection` when the
    /// server can’t be reached or its answer never came. Trying again after a lost answer is safe: when the server already
    /// has the new password, there’s nothing left to do. Once the statement is sent a cancel waits for the answer, which
    /// says which password the account has.
    public func changeExpiredPassword(_ profile: MySQLProfile, secrets: ConnectionSecrets, to newPassword: String,
                                      progress: (@Sendable (MySQLConnectProgress) -> Void)? = nil) async throws {
        if let problem = MySQLPasswordChange.problem(with: newPassword) { throw DatabaseError.configuration(message: problem) }
        let account = profile.authentication.userName?.trimmingCharacters(in: .whitespaces) ?? ""
        if let obstacle = MySQLPasswordChange.obstacle(profile, user: account) { throw DatabaseError.configuration(message: obstacle) }
        let (factory, tunnel) = try await makeFactory(profile, secrets: secrets, steps: StepReporter(nil), progress: progress)
        let change = MySQLPasswordChange(factory: factory, user: account, expiredPassword: secrets.password ?? "", newPassword: newPassword)
        do {
            try await change.run(progress: progress)
        } catch {
            await tunnel?.close()
            throw Task.isCancelled ? CancellationError() : error
        }
        await tunnel?.close()
    }

    /// A live session to an account whose password has expired: `changeExpiredPassword`, then `connect` with the new
    /// password. `passwordChanged` runs in between, once the server has taken the new password: the caller keeps it there,
    /// since the password has changed whether or not connecting works after it. Throws as both do.
    public func connect(_ profile: MySQLProfile, secrets: ConnectionSecrets, changingPasswordTo newPassword: String,
                        progress: (@Sendable (MySQLConnectProgress) -> Void)? = nil, passwordChanged: (@Sendable () async -> Void)? = nil) async throws
        -> any MySQLSession {
        try await changeExpiredPassword(profile, secrets: secrets, to: newPassword, progress: progress)
        await passwordChanged?()
        var renewed = secrets
        renewed.password = newPassword
        return try await connect(profile, secrets: renewed, progress: progress)
    }
}

/// One change of an expired password: the sign-in with the expired one, the statement, and what its refusals mean.
struct MySQLPasswordChange: Sendable {
    /// Opens the connection that changes it.
    let factory: MySQLConnectionFactory
    /// The account, as it signs in.
    let user: String
    /// The password that has expired, which signs in to change it.
    let expiredPassword: String
    /// The password to set.
    let newPassword: String

    /// Changes the password, as `MySQLConnector.changeExpiredPassword` says.
    func run(progress: (@Sendable (MySQLConnectProgress) -> Void)?) async throws {
        let connection: MySQLClientConnection
        do {
            connection = try await factory.open(database: nil, progress: progress, for: .passwordChange)
        } catch let expired as MySQLPasswordExpired {
            throw DatabaseError.configuration(message: "\(expired.server) doesn’t let \(user) in to change an expired password. \(Self.administratorAdvice)")
        } catch let refusal as DatabaseError {
            // The account no longer has the expired password: an earlier try changed it and its answer was lost, or
            // another program did meanwhile.
            if case .configuration = refusal, await hasNewPassword() { return }
            throw refusal
        }
        do {
            try Task.checkCancellation()
            // Not in this task: once the statement is sent, only the server’s answer says which password the account has.
            try await Task { try await setPassword(on: connection) }.value
        } catch {
            await connection.close()
            throw error
        }
        await connection.close()
    }

    /// Whether the account already signs in with the new password.
    private func hasNewPassword() async -> Bool {
        guard newPassword != expiredPassword else { return false }
        var factory = factory
        factory.signIn = MySQLSignIn(method: .password(user: user, password: newPassword))
        guard let connection = try? await factory.open(database: nil, for: .side) else { return false }
        await connection.close()
        return true
    }

    /// Runs the statement, and again with the expired password in it when the account must give its current one to change
    /// it.
    private func setPassword(on connection: MySQLClientConnection) async throws {
        let escapes = await !connection.serverStatus.contains(.noBackslashEscapes)
        let options = RelationalExecuteOptions(timeout: Self.answerLimit)
        do {
            do {
                _ = try await connection.runInternal(Self.statement(newPassword, backslashEscapes: escapes), options: options)
            } catch let error as MySQLServerError where error.code == Self.currentPasswordNeeded {
                _ = try await connection.runInternal(Self.statement(newPassword, replacing: expiredPassword, backslashEscapes: escapes), options: options)
            }
        } catch let error as MySQLServerError where !error.isTimeout && !error.isLostConnection {
            throw DatabaseError.configuration(message: refusal(error))
        } catch {
            throw DatabaseError.connection(message: "\(factory.place) didn’t answer whether it took the new password, so \(user) may already have it. Try again: PuggleDB finds out.")
        }
    }

    // MARK: Statements

    /// How long the server’s answer is waited for; a lost one is found out by trying again.
    static let answerLimit = Duration.seconds(30)

    /// ER_MISSING_CURRENT_PASSWORD: the account must give its current password to change it (`PASSWORD REQUIRE CURRENT`, or
    /// the server’s `password_require_current`).
    static let currentPasswordNeeded = 3892

    /// `ALTER USER USER() IDENTIFIED BY '…'`, which an account may run for itself without any privilege, and keeps its
    /// sign-in plug-in; with `REPLACE '…'` when it must give its current password. The server writes the passwords as
    /// `<secret>` in its logs.
    static func statement(_ newPassword: String, replacing current: String? = nil, backslashEscapes: Bool) -> String {
        func literal(_ password: String) -> String { MySQLConnectionFactory.literal(password, backslashEscapes: backslashEscapes) }
        return "ALTER USER USER() IDENTIFIED BY " + literal(newPassword) + (current.map { " REPLACE " + literal($0) } ?? "")
    }

    /// The longest password caching_sha2_password and sha256_password take, in bytes; the server answers a longer one with
    /// 1396, which doesn’t say why.
    static let longestPassword = 256

    // MARK: Sentences

    /// What to do when the account can’t change its password itself.
    static let administratorAdvice = "An administrator can set a new one with ALTER USER."

    /// What’s wrong with a new password before it’s sent, in a sentence, or nil.
    static func problem(with newPassword: String) -> String? {
        if newPassword.isEmpty { return "Type a new password." }
        if newPassword.contains("\0") { return "A password can’t hold a NUL character." }
        return nil
    }

    /// Why a connection with the profile’s settings can’t give `user` a new password, and what to do instead, in a
    /// sentence; nil when it can.
    static func obstacle(_ profile: MySQLProfile, user: String) -> String? {
        switch profile.authentication {
        case .password:
            guard profile.kind == .auroraMySQL, MySQLPrivileges.auroraReservedNames.contains(where: { $0.caseInsensitiveCompare(user) == .orderedSame }) else {
                return nil
            }
            return "\(user) is an account Amazon Aurora keeps for itself, and its password can’t be changed here: sign in as another account."
        case .secretsManager:
            return "It comes from AWS Secrets Manager, so set a new one there: rotating the secret gives the account a new password too."
        case .awsIAM:
            return "The connection signs in with IAM tokens rather than a password. \(administratorAdvice)"
        }
    }

    /// What the server’s refusal of the change means, and what to do, in a sentence. The server’s own message is left out
    /// when it could quote a password.
    func refusal(_ error: MySQLServerError) -> String {
        let place = factory.place
        switch error.code {
        case 1819:
            return "\(place) refused the new password: it doesn’t meet the server’s password policy. Choose a longer or more varied one."
        case 3638:
            return "\(place) refused the new password: \(user) has had it before, and the server’s password history doesn’t let it be used again yet. Choose another."
        case 4165:
            return "\(place) refused the new password: it’s too much like the old one, and the server’s password policy wants more of its characters changed. Choose another."
        case 1131:
            return "\(place) signs \(user) in as an anonymous account, which can’t change its password. An administrator can make an account of its own for \(user) with CREATE USER."
        case 1290 where error.message.localizedCaseInsensitiveContains("read-only") || error.message.localizedCaseInsensitiveContains("read_only"),
             1792, 1836:
            return "\(place) takes only reads, so it can’t change the password. " + (factory.profile.kind == .auroraMySQL
                ? "Connect through the cluster’s writer endpoint to change it there; the readers then have it too."
                : "Change it on the server this one replicates, which takes writes.")
        case 1396 where newPassword.utf8.count > Self.longestPassword:
            return "\(place) refused the new password: the account’s sign-in plug-in takes at most \(Self.longestPassword) bytes. Choose a shorter one."
        case 1044, 1142, 1227, 1396:
            return "\(place) doesn’t let \(user) change its own password\(quoted(error)). \(Self.administratorAdvice)"
        default:
            return "\(place) refused to change the password\(quoted(error)) (error \(error.code)). \(Self.administratorAdvice)"
        }
    }

    /// “: ” and the server’s own message, or nothing when the message might quote a password: it holds one of them, or
    /// it’s about a statement the server couldn’t parse (1064), which it quotes.
    private func quoted(_ error: MySQLServerError) -> String {
        let message = error.message.trimmingCharacters(in: CharacterSet(charactersIn: " .\n"))
        let holdsPassword = [newPassword, expiredPassword].contains { !$0.isEmpty && message.contains($0) }
        return error.code == 1064 || holdsPassword || message.isEmpty ? "" : ": " + message
    }
}
