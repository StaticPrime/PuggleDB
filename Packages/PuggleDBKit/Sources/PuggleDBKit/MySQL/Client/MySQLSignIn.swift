import Foundation
import os

// MARK: Credentials

/// The account and password one connection signs in with.
struct MySQLCredentials: Sendable {
    var user: String
    var password: String
    /// The password is an IAM token, which goes only over TLS, with `mysql_clear_password`.
    var isIAMToken: Bool

    init(user: String, password: String, isIAMToken: Bool = false) {
        self.user = user
        self.password = password
        self.isIAMToken = isIAMToken
    }
}

/// Where a session’s connections get their account and password: the profile’s user and keychain password, an IAM
/// token made for each connection (reused for ten minutes, as AWS advises), or the user name and password read from
/// AWS Secrets Manager once per session (and read again when a sign-in with them is refused, in case the secret was
/// rotated).
final class MySQLSignIn: Sendable {
    enum Method: Sendable {
        case password(user: String, password: String)
        /// An IAM token signed for the endpoint’s name and the profile’s port (never the address a test map sends the
        /// connection to).
        case iam(user: String, host: String, port: Int, region: String, credentials: AWSCredentials)
        case secret(id: String, region: String, credentials: AWSCredentials)
    }

    let method: Method
    /// Reads secrets; tests replace it.
    let readSecret: @Sendable (String, String, AWSCredentials) async throws -> RDSSecret
    private let secret = OSAllocatedUnfairLock<RDSSecret?>(initialState: nil)
    /// The password that took the place of `method`’s since the session connected.
    private let newPassword = OSAllocatedUnfairLock<String?>(initialState: nil)

    init(method: Method, readSecret: @escaping @Sendable (String, String, AWSCredentials) async throws -> RDSSecret = { id, region, credentials in
        try await AWSSecretsManager().secret(id, region: region, credentials: credentials)
    }) {
        self.method = method
        self.readSecret = readSecret
    }

    /// Whether the account comes from AWS Secrets Manager.
    var usesSecret: Bool {
        if case .secret = method { true } else { false }
    }

    /// Whether the password is an IAM token.
    var usesIAM: Bool {
        if case .iam = method { true } else { false }
    }

    /// The account name to show before signing in; a secret’s is known once it’s read.
    var userName: String? {
        switch method {
        case .password(let user, _), .iam(let user, _, _, _, _): user
        case .secret: secret.withLock { $0?.username }
        }
    }

    /// The password to sign in with from now on, where the account has a password of its own.
    func usePassword(_ password: String) {
        newPassword.withLock { $0 = password }
    }

    /// The account and password for the next connection. `refreshing` reads the secret again, or makes a new IAM
    /// token rather than reuse one.
    func credentials(refreshing: Bool = false) async throws -> MySQLCredentials {
        switch method {
        case .password(let user, let password):
            return MySQLCredentials(user: user, password: newPassword.withLock { $0 } ?? password)
        case .iam(let user, let host, let port, let region, let credentials):
            let token = MySQLIAMTokenCache.shared.token(host: host, port: port, user: user, region: region, credentials: credentials, fresh: refreshing)
            return MySQLCredentials(user: user, password: token, isIAMToken: true)
        case .secret(let id, let region, let credentials):
            if !refreshing, let known = secret.withLock({ $0 }) {
                return MySQLCredentials(user: known.username, password: known.password)
            }
            let read = try await readSecret(id, region, credentials)
            secret.withLock { $0 = read }
            return MySQLCredentials(user: read.username, password: read.password)
        }
    }
}

/// IAM tokens already made, reused for ten minutes (a token is good for fifteen, and is checked only when signing in),
/// so a burst of connections signs one token instead of many, as AWS advises. Keyed by everything the token is signed
/// for.
final class MySQLIAMTokenCache: Sendable {
    static let shared = MySQLIAMTokenCache()
    /// How long a token is reused.
    static let reuseLimit: TimeInterval = 600

    private struct Key: Hashable {
        var host: String
        var port: Int
        var user: String
        var region: String
        var accessKeyID: String
        var sessionToken: String?
    }

    private let tokens = OSAllocatedUnfairLock<[Key: (token: String, madeAt: Date)]>(initialState: [:])

    /// A token for signing in to `host:port` as `user`: the one made in the last ten minutes, or a new one (always a
    /// new one when `fresh`, after a refused sign-in).
    func token(host: String, port: Int, user: String, region: String, credentials: AWSCredentials, now: Date = Date(), fresh: Bool = false) -> String {
        let key = Key(host: host.lowercased(), port: port, user: user, region: region, accessKeyID: credentials.accessKeyID,
                      sessionToken: credentials.sessionToken)
        if !fresh, let known = tokens.withLock({ $0[key] }), now.timeIntervalSince(known.madeAt) < Self.reuseLimit, now >= known.madeAt {
            return known.token
        }
        let token = RDSAuthToken.make(host: host, port: port, user: user, region: region, credentials: credentials, date: now)
        tokens.withLock { tokens in
            tokens = tokens.filter { now.timeIntervalSince($0.value.madeAt) < Self.reuseLimit }
            tokens[key] = (token, now)
        }
        return token
    }

    /// Forgets every token.
    func removeAll() {
        tokens.withLock { $0 = [:] }
    }
}

// MARK: Signing in

/// The sign-in exchange after the handshake: the handshake response with the first plug-in’s answer, then whatever
/// the server asks for (a switch to another plug-in, caching_sha2_password’s full authentication, the server’s RSA key)
/// until it says OK or refuses.
enum MySQLAuthenticator {
    /// The most packets a sign-in exchanges before PuggleDB gives up on it.
    static let maximumRounds = 8

    /// What a sign-in ends with: the server’s OK, and when the certificate waits for the password’s proof (a MariaDB
    /// connection’s, `provesCertificate`), what the server keeps of the password for the plug-in that signed in.
    struct Outcome: Sendable {
        var ok: MySQLOK
        var passwordHash: [UInt8]?
    }

    /// Signs in; returns the server’s OK. Without TLS the server’s RSA key is asked for, or used, only with
    /// `mayFetchPublicKey`. Throws `MySQLServerError` for the server’s refusal, `MySQLAuthError` for one the client makes
    /// (a clear-text password without TLS, or a key it may not fetch), and `MySQLProtocolError`.
    ///
    /// A MariaDB connection (`mariaDB`) also answers MariaDB’s own plug-ins (`MariaDBAuthPlugin`), whose nonces are taken
    /// whole and whose data may come without the 0x01 before it. While its certificate waits for the password’s proof
    /// (`provesCertificate`), only plug-ins that never send the password itself are answered; another throws
    /// `MariaDBUnprovenCertificate`.
    static func signIn(_ packets: MySQLDirectPackets, credentials: MySQLCredentials, database: String?, attributes: [(String, String)],
                       mayFetchPublicKey: Bool, mariaDB: Bool = false, provesCertificate: Bool = false) async throws -> Outcome {
        let stream = packets.stream
        let greeting = stream.greeting
        let capabilities = stream.capabilities
        let isSecure = stream.tlsVersion != nil
        var scramble = greeting.scramble
        var plugin = MySQLAuthPlugin(rawValue: greeting.authPlugin) ?? .nativePassword
        // The greeting’s plug-in is only the server’s default: one this connection can’t use waits until the account needs it.
        if plugin == .clearPassword || (plugin == .sha256Password && !mayFetchPublicKey), !isSecure { plugin = .nativePassword }
        var awaitingKey = false
        // A MariaDB plug-in being answered, parsec’s nonce while its salt is awaited, and what its server keeps of the password.
        var ownPlugin: MariaDBAuthPlugin?
        var parsecNonce: [UInt8]?
        var parsecHash: [UInt8]?
        if mariaDB, provesCertificate, plugin != .nativePassword { throw MariaDBUnprovenCertificate() }
        let first = try answer(plugin, credentials: credentials, scramble: scramble, isSecure: isSecure, awaitingKey: &awaitingKey)
        let response = MySQLHandshakeResponse.packet(capabilities: capabilities, collation: greeting.handshakeCollation, user: credentials.user,
                                                     authResponse: first, database: database, plugin: plugin.rawValue, attributes: attributes)
        var sequence = try await packets.send(response, sequenceID: stream.nextSequenceID)
        for _ in 0..<maximumRounds {
            let packet = try await packets.next()
            // Numbered on from what was sent, as MySQL’s own client checks; a refusal says why whatever its number.
            guard packet.firstSequenceID == sequence || packet.isError else {
                throw MySQLProtocolError("a reply was numbered \(packet.firstSequenceID) where \(sequence) was due")
            }
            sequence = packet.sequenceID &+ 1
            guard let header = packet.header else { throw MySQLProtocolError("a sign-in reply is empty") }
            switch header {
            case 0x00:
                let ok = try MySQLOK(packet.payload, capabilities: capabilities)
                guard mariaDB, provesCertificate else { return Outcome(ok: ok) }
                return Outcome(ok: ok, passwordHash: MariaDBAuthPlugin.passwordHash(plugin: plugin, own: ownPlugin, parsecHash: parsecHash,
                                                                                   password: credentials.password))
            case 0xFF:
                throw try MySQLErrorPacket(packet.payload).serverError
            case 0xFE:
                guard packet.payload.count > 1 else {
                    throw MySQLAuthError("The server asked for the sign-in of MySQL 4.0 (mysql_old_password), which PuggleDB doesn’t do.")
                }
                var reader = MySQLReader(packet.payload, offset: 1)
                let name = reader.readNullTerminatedString()
                var data = reader.readRest()
                if mariaDB, let own = MariaDBAuthPlugin(rawValue: name) {
                    // MariaDB’s own plug-ins take their nonce whole: it may end with a zero byte.
                    ownPlugin = own
                    switch own {
                    case .ed25519:
                        sequence = try await packets.send(try MariaDBAuthPlugin.ed25519Answer(password: credentials.password, nonce: data),
                                                          sequenceID: sequence)
                    case .parsec:
                        parsecNonce = data
                        // An empty packet asks for the salt.
                        sequence = try await packets.send([], sequenceID: sequence)
                    case .gssapi:
                        throw MySQLAuthError(MariaDBAuthPlugin.gssapiRefusal)
                    }
                    continue
                }
                if data.last == 0 { data.removeLast() }
                guard let next = MySQLAuthPlugin(rawValue: name) else {
                    throw MySQLAuthError("The server asked for the sign-in plug-in \(name), which PuggleDB doesn’t know.")
                }
                if mariaDB {
                    if provesCertificate, next != .nativePassword { throw MariaDBUnprovenCertificate() }
                    ownPlugin = nil
                }
                if next == .clearPassword, !isSecure {
                    throw MySQLAuthError(credentials.isIAMToken
                        ? "The server asked for the IAM token in clear text without TLS, and PuggleDB sends it only over TLS. Choose a TLS mode other than Disabled."
                        : "The server asked for the password in clear text (mysql_clear_password) without TLS, and PuggleDB sends it only over TLS. Choose a TLS mode other than Disabled.")
                }
                if next == .sha256Password, !isSecure, !mayFetchPublicKey, !credentials.password.isEmpty { throw publicKeyRefusal }
                plugin = next
                scramble = data
                awaitingKey = false
                let bytes = try answer(plugin, credentials: credentials, scramble: scramble, isSecure: isSecure, awaitingKey: &awaitingKey)
                sequence = try await packets.send(bytes, sequenceID: sequence)
            case 0x01:
                let data = Array(packet.payload.dropFirst())
                if mariaDB, let nonce = parsecNonce {
                    (sequence, parsecHash) = try await answerParsec(data, nonce: nonce, credentials: credentials, packets: packets, sequence: sequence)
                    parsecNonce = nil
                    continue
                }
                if awaitingKey {
                    awaitingKey = false
                    guard mayFetchPublicKey else { throw publicKeyRefusal }
                    let encrypted = try MySQLAuthPlugin.rsaEncrypted(password: credentials.password, scramble: scramble, publicKeyPEM: data)
                    sequence = try await packets.send(encrypted, sequenceID: sequence)
                    continue
                }
                switch plugin {
                case .cachingSHA2Password where data == [MySQLAuthPlugin.fastAuthSuccess]:
                    continue
                case .cachingSHA2Password where data == [MySQLAuthPlugin.performFullAuthentication]:
                    if isSecure {
                        sequence = try await packets.send(MySQLAuthPlugin.clearText(credentials.password), sequenceID: sequence)
                    } else {
                        guard mayFetchPublicKey else { throw publicKeyRefusal }
                        awaitingKey = true
                        sequence = try await packets.send([MySQLAuthPlugin.requestPublicKey], sequenceID: sequence)
                    }
                case .cachingSHA2Password, .sha256Password:
                    // The server sent its RSA key without being asked (sha256_password does).
                    guard mayFetchPublicKey else { throw publicKeyRefusal }
                    let encrypted = try MySQLAuthPlugin.rsaEncrypted(password: credentials.password, scramble: scramble, publicKeyPEM: data)
                    sequence = try await packets.send(encrypted, sequenceID: sequence)
                case .nativePassword, .clearPassword:
                    throw MySQLProtocolError("the server sent more sign-in data for \(plugin.rawValue)")
                }
            default:
                // MariaDB sends a plug-in’s data as it is, unless its first byte could be read as something else.
                if mariaDB, let nonce = parsecNonce {
                    (sequence, parsecHash) = try await answerParsec(packet.payload, nonce: nonce, credentials: credentials, packets: packets,
                                                                    sequence: sequence)
                    parsecNonce = nil
                    continue
                }
                throw MySQLProtocolError("a sign-in reply starts with 0x\(String(header, radix: 16))")
            }
        }
        throw MySQLAuthError("The sign-in went back and forth more than \(maximumRounds) times without finishing, so PuggleDB stopped it.")
    }

    /// parsec’s answer to the server’s salt: sends the client’s nonce and the signature; returns the next sequence ID and what
    /// the server keeps of the password.
    private static func answerParsec(_ saltPacket: [UInt8], nonce: [UInt8], credentials: MySQLCredentials, packets: MySQLDirectPackets,
                                     sequence: UInt8) async throws -> (UInt8, [UInt8]) {
        let salt = try MariaDBAuthPlugin.ParsecSalt(saltPacket)
        let exchange = try MariaDBAuthPlugin.parsec(password: credentials.password, serverNonce: nonce, salt: salt,
                                                     clientNonce: MariaDBAuthPlugin.randomNonce())
        return (try await packets.send(exchange.answer, sequenceID: sequence), exchange.passwordHash)
    }

    /// The client’s refusal to take whichever RSA key answers.
    static let publicKeyRefusal = MySQLAuthError("The server can’t check the password without TLS unless PuggleDB fetches its public key to encrypt it with, and the connection doesn’t allow that: someone able to change the traffic could send a key of their own and read the password. Use TLS, or allow fetching the server’s public key in the connection’s TLS settings.")

    /// A plug-in’s answer to the scramble: the hashed password, the password in clear over TLS, or a request for the
    /// server’s RSA key (`awaitingKey` set) to encrypt it with.
    static func answer(_ plugin: MySQLAuthPlugin, credentials: MySQLCredentials, scramble: [UInt8], isSecure: Bool, awaitingKey: inout Bool) throws
        -> [UInt8] {
        switch plugin {
        case .nativePassword:
            return MySQLAuthPlugin.nativeScramble(password: credentials.password, scramble: scramble)
        case .cachingSHA2Password:
            return MySQLAuthPlugin.cachingSHA2Scramble(password: credentials.password, scramble: scramble)
        case .sha256Password:
            if isSecure { return MySQLAuthPlugin.clearText(credentials.password) }
            if credentials.password.isEmpty { return [0] }
            awaitingKey = true
            return [MySQLAuthPlugin.sha256RequestPublicKey]
        case .clearPassword:
            guard isSecure else {
                throw MySQLAuthError("PuggleDB sends a password in clear text only over TLS. Choose a TLS mode other than Disabled.")
            }
            return MySQLAuthPlugin.clearText(credentials.password)
        }
    }
}

// MARK: Sentences

/// The sentences for a refused connection or sign-in (an expired password has an error of its own,
/// `MySQLPasswordExpired`).
enum MySQLSignInWords {
    /// What the person needs to know about the server’s refusal: a sentence for the errors people meet (wrong password,
    /// TLS required, unknown database, too many connections…), the server’s own message otherwise. Account problems
    /// are `.configuration`; a server that can’t take the connection now is `.connection`.
    static func refusal(_ error: MySQLServerError, user: String, database: String?, place: String, signIn: MySQLSignIn?) -> DatabaseError {
        let database = database.flatMap { $0.isEmpty ? nil : $0 }
        switch error.code {
        case 1045:
            if signIn?.usesIAM == true {
                return .configuration(message: "\(place) refused the IAM token for \(user). Check that the cluster has IAM database authentication on, that the account was made IDENTIFIED WITH AWSAuthenticationPlugin AS 'RDS', that the AWS keys may use rds-db:connect for it, and that the Mac’s clock is right.")
            }
            if signIn?.usesSecret == true {
                return .configuration(message: "\(place) refused the user name and password in the secret for \(user). Check that the secret holds this cluster’s account.")
            }
            return .configuration(message: "\(place) refused the sign-in as \(user): the password is wrong, or the account can’t sign in from this Mac.")
        case 1698:
            return .configuration(message: "\(place) refused the sign-in as \(user): the account signs in as the operating system’s user on the server itself "
                + "(the auth_socket plug-in, as root does on several Linux systems), through the server’s own socket and with no password, so it can’t sign in over "
                + "the network. Sign in as an account with a password. Someone who can sign in on the server can make one, or give this one a password with "
                + "ALTER USER '\(user)'@'…' IDENTIFIED WITH caching_sha2_password BY '…'.")
        case 1044:
            return .configuration(message: "\(user) may not use the database “\(database ?? "")” on \(place). Choose another database, or ask for access to it.")
        case 1049:
            return .configuration(message: "The database “\(database ?? "")” doesn’t exist on \(place). Check the connection’s database.")
        case 3159:
            return .configuration(message: "\(place) takes only TLS connections (require_secure_transport is on). Choose a TLS mode other than Disabled.")
        case 1040, 1203:
            return .connection(message: "\(place) has too many connections open. Close some, or try again in a moment.")
        case 1129:
            return .connection(message: "\(place) has blocked this Mac after too many failed connections. An administrator can unblock it with TRUNCATE TABLE performance_schema.host_cache.")
        case 1130:
            return .configuration(message: "\(place) doesn’t let this Mac connect: \(error.message)")
        case 1251:
            return .configuration(message: "\(place) asks for a sign-in PuggleDB doesn’t know: \(error.message)")
        case 1524:
            if signIn?.usesIAM == true {
                return .configuration(message: "\(place) can’t check IAM tokens: \(error.message). Turn on IAM database authentication for the cluster.")
            }
            if MySQLAdvice.plugin(in: error.message) == "mysql_native_password" {
                return .configuration(message: "\(place) can’t sign \(user) in: the account uses mysql_native_password, which this server doesn’t load "
                    + "(MySQL 8.4 turns it off by default, and MySQL 9.0 removed it). An administrator can move the account to caching_sha2_password with "
                    + "ALTER USER '\(user)'@'…' IDENTIFIED WITH caching_sha2_password BY '…', or on MySQL 8.4 load the plug-in again with "
                    + "mysql_native_password=ON in the server’s options.")
            }
            return .configuration(message: "\(place) doesn’t have the plug-in \(user) signs in with: \(error.message)")
        case 3118:
            return .configuration(message: "The account \(user) is locked on \(place).")
        case 1226:
            return .connection(message: "\(user) has used up a resource limit on \(place): \(error.message)")
        case 1053, 1927, 3169:
            return .connection(message: "\(place) ended the connection while signing in: \(error.message)")
        default:
            return .connection(message: "\(place) refused the connection: \(error.message) (error \(error.code))")
        }
    }

    /// Whether the server refused the connection for want of room: too many connections open, or too many for the
    /// account (`max_user_connections`, the server’s or the account’s own); other resource limits last the hour.
    static func isNoRoom(_ error: MySQLServerError) -> Bool {
        [1040, 1203].contains(error.code) || (error.code == 1226 && error.message.contains("max_user_connections"))
    }
}

/// Splits init statements into single statements at semicolons outside quotes, backticks and comments; empty pieces,
/// and pieces that are only comments (which the server would refuse as an empty query), are dropped. It reads scalar by
/// scalar, as the server does: a quote with a combining mark after it is still a quote.
enum MySQLInitStatements {
    static func split(_ text: String) -> [String] {
        var statements: [String] = []
        var current = String.UnicodeScalarView()
        var hasCode = false
        var quote: Unicode.Scalar?
        var lineComment = false
        var blockComment = false
        let characters = Array(text.unicodeScalars)
        var index = 0
        func end() {
            let statement = String(current).trimmingCharacters(in: .whitespacesAndNewlines)
            if hasCode, !statement.isEmpty { statements.append(statement) }
            current = String.UnicodeScalarView()
            hasCode = false
        }
        while index < characters.count {
            let character = characters[index]
            let next = index + 1 < characters.count ? characters[index + 1] : nil
            index += 1
            if lineComment {
                current.append(character)
                if character == "\n" { lineComment = false }
                continue
            }
            if blockComment {
                current.append(character)
                if character == "*", next == "/" {
                    current.append("/")
                    index += 1
                    blockComment = false
                }
                continue
            }
            if let open = quote {
                current.append(character)
                if character == "\\", open != "`", let next {
                    current.append(next)
                    index += 1
                } else if character == open {
                    quote = nil
                }
                continue
            }
            switch character {
            case "'", "\"", "`":
                quote = character
                hasCode = true
                current.append(character)
            case "#":
                lineComment = true
                current.append(character)
            case "-" where next == "-" && (index + 1 >= characters.count || characters[index + 1].properties.isWhitespace):
                lineComment = true
                current.append(character)
            case "/" where next == "*":
                blockComment = true
                current.append(character)
                current.append("*")
                index += 1
            case ";":
                end()
            default:
                if !character.properties.isWhitespace { hasCode = true }
                current.append(character)
            }
        }
        end()
        return statements
    }
}
