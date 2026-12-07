import CryptoKit
import Foundation

/// How a connection signed in to Amazon Redshift, for Test Connection.
public enum RedshiftSignInMethod: Hashable, Sendable {
    /// Redshift asked for nothing.
    case noPassword
    /// The password itself, as the server asked (over TLS unless the SSL mode turned TLS off).
    case cleartextPassword
    /// MD5 of the password, salted with the user name and the server's salt: how a plain password is kept.
    case md5
    /// The SHA-256 digest exchange: how a password kept as `sha256|…` is checked.
    case sha256Digest
    /// SCRAM-SHA-256, which a server in front of Redshift's endpoint may ask for.
    case scram
    /// An identity provider's token.
    case identityProviderToken

    /// "MD5", for "Signed in as alice with MD5."
    public var phrase: String {
        switch self {
        case .noPassword: "no password: the server asked for none"
        case .cleartextPassword: "a password"
        case .md5: "an MD5-hashed password"
        case .sha256Digest: "a SHA-256 password digest"
        case .scram: "SCRAM-SHA-256"
        case .identityProviderToken: "an identity provider’s token"
        }
    }
}

/// Redshift's SHA-256 digest exchange (authentication request 13): the server sends the hash algorithm (0, SHA-256), the
/// salt the password is kept with and a nonce; the client answers with SHA-256(SHA-256(password ‖ salt) ‖ server
/// nonce ‖ client nonce) and its nonce, the Unix time in milliseconds as decimal text.
enum RedshiftPasswordDigest {
    /// The only algorithm Redshift's clients know.
    static let sha256: Int32 = 0

    static func digest(password: String, salt: [UInt8], serverNonce: [UInt8], clientNonce: [UInt8]) -> [UInt8] {
        let stored = Array(SHA256.hash(data: Array(password.utf8) + salt))
        return Array(SHA256.hash(data: stored + serverNonce + clientNonce))
    }

    /// The client's nonce for now: milliseconds since 1970, as decimal digits.
    static func clientNonce(at date: Date = Date()) -> [UInt8] {
        Array(String(Int64((date.timeIntervalSince1970 * 1000).rounded(.down))).utf8)
    }
}

/// Answers Redshift's authentication requests for one connection with the credential it signs in with: a password as
/// MD5, the SHA-256 digest exchange, SCRAM or itself, or an identity provider's token. Throws
/// `DatabaseError.configuration` with a sentence when the server asks for something the credential can't give.
final class RedshiftSignInExchange: @unchecked Sendable {
    private let credential: RedshiftCredential
    private let usesTLS: Bool
    private let clientNonce: @Sendable () -> [UInt8]
    private var scram: PGSCRAMClient?
    /// How the connection signed in, once the server said OK.
    private(set) var method: RedshiftSignInMethod?

    init(credential: RedshiftCredential, usesTLS: Bool, clientNonce: @escaping @Sendable () -> [UInt8] = { RedshiftPasswordDigest.clientNonce() }) {
        self.credential = credential
        self.usesTLS = usesTLS
        self.clientNonce = clientNonce
    }

    /// The user the startup message names: the password's user, or for a token the one the profile names (Redshift
    /// reads the user from the token when none is named).
    static func startupUser(for credential: RedshiftCredential, profileUser: String) -> String {
        switch credential {
        case .password(let password): password.user
        case .identityProviderToken: profileUser.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    /// The message to send for `request`, or nil when there's nothing to send.
    func respond(to request: PGAuthenticationRequest, place: String) throws -> [UInt8]? {
        switch request {
        case .ok:
            if method == nil { method = .noPassword }
            return nil
        case .cleartextPassword:
            let password = try password(asked: "the password")
            method = .cleartextPassword
            return PGFrontend.password(password.password)
        case .md5Password(let salt):
            let password = try password(asked: "an MD5-hashed password")
            method = .md5
            return PGFrontend.password(PGMD5.response(user: password.user, password: password.password, salt: salt))
        case .digestPassword(let algorithm, let salt, let serverNonce):
            let password = try password(asked: "a SHA-256 password digest")
            guard algorithm == RedshiftPasswordDigest.sha256 else {
                throw DatabaseError.configuration(
                    message: "\(place) asked for the password hashed with an algorithm PuggleDB doesn’t know (\(algorithm)). Only SHA-256 (0) is supported."
                )
            }
            let nonce = clientNonce()
            method = .sha256Digest
            let digest = RedshiftPasswordDigest.digest(password: password.password, salt: salt, serverNonce: serverNonce, clientNonce: nonce)
            return PGFrontend.digestPassword(digest: digest, clientNonce: nonce)
        case .identityProviderToken:
            guard case .identityProviderToken(let token) = credential else {
                throw DatabaseError.configuration(
                    message: "\(place) asked for an identity provider’s token, but the connection signs in with a user name and password. Choose the sign-in "
                        + "method that matches how the user signs in to Redshift."
                )
            }
            guard usesTLS else {
                throw DatabaseError.configuration(
                    message: "PuggleDB sends an identity provider’s token only over TLS, and this connection has none. Choose the SSL mode require, "
                        + "verify-ca or verify-full."
                )
            }
            method = .identityProviderToken
            return PGFrontend.identityProviderToken(token.token)
        case .sasl(let mechanisms):
            guard mechanisms.contains("SCRAM-SHA-256") else {
                let names = mechanisms.isEmpty ? "a SASL mechanism it didn’t name" : mechanisms.joined(separator: ", ")
                throw DatabaseError.configuration(message: "\(place) asked for sign-in with \(names), which PuggleDB doesn’t support.")
            }
            let password = try password(asked: "a SCRAM password")
            let client = PGSCRAMClient(password: password.password, binding: .none)
            scram = client
            return PGFrontend.saslInitialResponse(mechanism: client.mechanism, data: Array(client.clientFirstMessage.utf8))
        case .saslContinue(let data):
            guard var client = scram else { throw Self.unexpected("a SCRAM step", place: place) }
            do {
                let final = try client.clientFinalMessage(serverFirst: String(decoding: data, as: UTF8.self))
                scram = client
                return PGFrontend.authenticationData(Array(final.utf8))
            } catch {
                throw DatabaseError.connection(message: "\(place) sent a SCRAM message PuggleDB couldn’t use, so it stopped signing in.")
            }
        case .saslFinal(let data):
            guard let client = scram else { throw Self.unexpected("a SCRAM step", place: place) }
            do {
                try client.verifyServerFinal(String(decoding: data, as: UTF8.self))
            } catch {
                throw DatabaseError.connection(message: "\(place) couldn’t prove it knows the password, so PuggleDB stopped signing in.")
            }
            method = .scram
            return nil
        case .gss, .gssContinue, .sspi, .kerberosV5:
            throw DatabaseError.configuration(message: "\(place) asked for Kerberos sign-in, which Amazon Redshift connections don’t use.")
        case .scmCredential:
            throw DatabaseError.configuration(message: "\(place) asked for a local socket’s credentials, which PuggleDB doesn’t use.")
        case .unknown(let code):
            throw DatabaseError.configuration(message: "\(place) asked for a sign-in method PuggleDB doesn’t know (\(code)).")
        }
    }

    /// The password, when the credential is one.
    private func password(asked what: String) throws -> RedshiftPasswordCredential {
        guard case .password(let password) = credential else {
            throw DatabaseError.configuration(
                message: "Amazon Redshift asked for \(what), but the connection signs in with an identity provider’s token. Check that the identity "
                    + "provider is set up in Redshift (CREATE IDENTITY PROVIDER) and that the connection names it."
            )
        }
        guard !password.password.isEmpty else {
            throw DatabaseError.configuration(message: "Amazon Redshift asked for the password for \(password.user). Enter it in the connection’s settings.")
        }
        return password
    }

    private static func unexpected(_ what: String, place: String) -> DatabaseError {
        .connection(message: "\(place) sent \(what) PuggleDB didn’t ask for, so it stopped signing in.")
    }
}

/// Sentences for Redshift's refusal to let a connection in, by SQLSTATE and in Redshift's words.
enum RedshiftSignInErrors {
    /// Whether the server is there but has no room for the connection (SQLSTATE class 53).
    static func isFull(_ notice: PGNotice) -> Bool { notice.code.hasPrefix("53") }

    /// Whether the server refused the credential itself (SQLSTATE class 28), so a new one may get in.
    static func refusesCredential(_ notice: PGNotice) -> Bool {
        notice.code.hasPrefix("28") && !requiresTLS(notice) && !refusesPlainConnection(notice)
    }

    /// Whether the server refuses connections without TLS ("no pg_hba.conf entry … SSL off").
    static func requiresTLS(_ notice: PGNotice) -> Bool {
        notice.code.hasPrefix("28") && notice.message.contains("pg_hba.conf") && notice.message.contains("SSL off")
    }

    /// Whether the server refuses encrypted connections ("no pg_hba.conf entry … SSL on").
    static func refusesPlainConnection(_ notice: PGNotice) -> Bool {
        notice.code.hasPrefix("28") && notice.message.contains("pg_hba.conf") && notice.message.contains("SSL on")
    }

    /// Whether a user is one IAM's temporary credentials name: "IAM:alice" (GetClusterCredentials), "IAMA:alice" (an IAM
    /// user's identity) or "IAMR:analyst" (an IAM role's).
    static func isTemporaryUser(_ user: String) -> Bool {
        ["IAM:", "IAMA:", "IAMR:"].contains { user.hasPrefix($0) }
    }

    static func describe(_ notice: PGNotice, user: String, credential: RedshiftCredential, database: String, place: String,
                         deployment: RedshiftDeployment) -> DatabaseError {
        let message = notice.message
        let who = user.isEmpty ? "the identity provider’s user" : user
        if requiresTLS(notice) {
            return .configuration(message: "Amazon Redshift takes only encrypted connections here (\(message)). Choose the SSL mode require, verify-ca or verify-full.")
        }
        switch notice.code {
        case "28000", "28P01":
            if case .identityProviderToken = credential {
                return .configuration(message: "Amazon Redshift refused the identity provider’s token: \(message).")
            }
            if message.contains("password authentication failed") {
                if isTemporaryUser(user) {
                    return .configuration(message: "Amazon Redshift refused the temporary credentials for \(user): \(message).")
                }
                return .configuration(message: "Amazon Redshift refused the password for \(who): it’s wrong, or \(who) can’t sign in with a password.")
            }
            return .configuration(message: "Amazon Redshift refused to sign in \(who): \(message).")
        case "3D000":
            return .configuration(message: "There’s no database \(database) on \(place). Check the database name.")
        case "42501":
            return .configuration(message: "\(who) isn’t allowed to connect to \(database): \(message).")
        case "57P03":
            let what = deployment == .serverless ? "the workgroup may still be starting" : "the cluster may be resuming, rebooting or resizing"
            return .connection(message: "\(place) isn’t taking connections right now (\(message)): \(what). Try again in a moment.")
        case "53300":
            return .connection(message: "\(place) has no room for another connection (\(message)). Close some connections, and try again.")
        default:
            if isFull(notice) { return .connection(message: "\(place) couldn’t start a session (\(message)).") }
            return .connection(message: "\(place) refused the connection: \(message) (SQLSTATE \(notice.code)).")
        }
    }
}
