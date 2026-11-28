import Foundation

/// What MONGODB-OIDC sign-in needs besides the user name: the connection's token cache, how to get tokens (the
/// browser), and the hosts it may sign in to.
struct OIDCSignInContext: Sendable {
    var cache: OIDCTokenCache
    var flow: any OIDCHumanFlow
    /// `ALLOWED_HOSTS`, or the spec's defaults.
    var allowedHosts: [String]
}

/// Why MONGODB-OIDC sign-in stopped before the identity provider was involved.
enum OIDCAuthenticationError: Error, Hashable, Sendable {
    /// The host isn't in `ALLOWED_HOSTS`.
    case hostNotAllowed(String)
    /// The server's identity provider settings have no client ID, which signing a person in needs.
    case noClientID
    /// The server's identity provider settings couldn't be read.
    case malformedProviderInfo(String)

    var databaseError: DatabaseError {
        switch self {
        case .hostNotAllowed(let host):
            .configuration(
                message: "PuggleDB signs in with an identity provider only on allowed hosts, and \(host) isn’t one. "
                    + "If you trust it, add it to ALLOWED_HOSTS in the connection’s authentication settings."
            )
        case .noClientID:
            .configuration(
                message: "This deployment isn’t set up for signing in with a browser: its identity provider settings have no client ID. "
                    + "Ask its administrator to add one."
            )
        case .malformedProviderInfo(let reason):
            .connection(message: "The server’s identity provider settings couldn’t be read: \(reason).")
        }
    }
}

/// The authentication spec's `ALLOWED_HOSTS` rule: a pattern names a host exactly, or with a leading `*.` every host
/// below a domain (`*.example.com` matches `db.example.com` and `a.b.example.com`, but not `example.com` or
/// `badexample.com`). Hosts compare in any case, without ports, brackets or a trailing dot.
enum OIDCAllowedHosts {
    /// The patterns of an `ALLOWED_HOSTS` value: separated by commas, spaces trimmed. Unset or empty means the spec's
    /// defaults.
    static func patterns(from property: String?) -> [String] {
        let patterns = (property ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return patterns.isEmpty ? Authentication.defaultAllowedHosts : patterns
    }

    static func allows(_ host: String, patterns: [String]) -> Bool {
        let host = normalized(host)
        guard !host.isEmpty else { return false }
        return patterns.contains { pattern in
            let pattern = normalized(pattern)
            if pattern.hasPrefix("*.") {
                let domain = pattern.dropFirst(2)
                return !domain.isEmpty && host.hasSuffix("." + domain)
            }
            return host == pattern
        }
    }

    private static func normalized(_ host: String) -> String {
        var text = host.lowercased()
        if text.hasPrefix("["), text.hasSuffix("]") { text = String(text.dropFirst().dropLast()) }
        if text.hasSuffix(".") { text = String(text.dropLast()) }
        return text
    }
}

extension OIDCProviderInfo {
    /// Reads the server's `IdpInfo` (`{ issuer, clientId, requestScopes }`) from the principal step's payload.
    init(idpInfo bytes: [UInt8]) throws(OIDCAuthenticationError) {
        let document: BSONDocument
        do {
            document = try BSONDocument(bsonBytes: bytes)
        } catch {
            throw .malformedProviderInfo("they aren’t a BSON document")
        }
        guard let issuerText = document["issuer"]?.stringValue, let issuer = URL(string: issuerText), issuer.scheme != nil, issuer.host != nil else {
            throw .malformedProviderInfo("they name no issuer address")
        }
        let clientID = document["clientId"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        let scopes = document["requestScopes"]?.arrayValue?.compactMap(\.stringValue) ?? []
        self.init(issuer: issuer, clientID: clientID, scopes: scopes)
    }
}

/// MONGODB-OIDC's messages (authentication spec, Conversation).
enum OIDCMessages {
    static let mechanismName = "MONGODB-OIDC"

    /// The principal step's payload: `{ n: username }`, or `{}` without one.
    static func principalStep(username: String) -> [UInt8] {
        var document = BSONDocument()
        if !username.isEmpty { document.append("n", .string(username)) }
        return (try? document.bsonBytes()) ?? []
    }

    /// The JWT step's payload: `{ jwt: access token }`.
    static func jwtStep(_ token: OIDCToken) -> [UInt8] {
        let document: BSONDocument = ["jwt": .string(token.value)]
        return (try? document.bsonBytes()) ?? []
    }
}

/// A `hello`'s `speculativeAuthenticate`: the cached access token as a one-step `saslStart`, so a new connection
/// signs in without a round trip of its own.
struct SpeculativeAuthentication: Sendable {
    var command: BSONDocument
    var token: OIDCToken
}

extension Authenticator {
    /// MONGODB-OIDC as the spec's human flow has it. The host is checked first, so nothing is sent to a host that
    /// isn't allowed. Then, until one works:
    ///
    /// 1. The cached access token, in one step. A refusal (AuthenticationFailed) drops it and starts over.
    /// 2. A new access token from the cached refresh token, in one step. A refusal drops both and starts over.
    /// 3. The two-step conversation: the principal step names the identity provider; the person signs in through the
    ///    browser (or another connection already has); the access token completes the conversation.
    func authenticateOIDC(on connection: WireConnection, timeout: Duration?) async throws {
        guard let oidc else { throw DatabaseError.configuration(message: "Signing in with an identity provider isn’t available here.") }
        try checkAllowed(connection.address, oidc)
        var tried: Set<OIDCToken> = []
        // Each pass ends signed in, failed, or with a token dropped; a handful is plenty.
        for _ in 0..<3 {
            if let token = await oidc.cache.accessToken, !tried.contains(token) {
                tried.insert(token)
                if try await oidcOneStep(token, on: connection, timeout: timeout) { return }
                await oidc.cache.invalidate(token)
                continue
            }
            if let token = try await oidc.cache.refreshedAccessToken(using: oidc.flow), !tried.contains(token) {
                tried.insert(token)
                if try await oidcOneStep(token, on: connection, timeout: timeout) { return }
                await oidc.cache.dropRefreshToken()
                await oidc.cache.invalidate(token)
                continue
            }
            break
        }
        try await oidcTwoStep(on: connection, timeout: timeout, context: oidc)
    }

    /// Signs in on a connection whose sign-in expired (the server's ReauthenticationRequired): the token it used is
    /// dropped from the cache unless another connection already replaced it, and the sign-in runs again, without a
    /// `hello` and without speculative authentication.
    func reauthenticate(_ connection: WireConnection, timeout: Duration?) async throws {
        guard mechanism == .oidc, let oidc else { return }
        if let token = connection.oidcAccessToken.value { await oidc.cache.invalidate(token) }
        connection.oidcAccessToken.set(nil)
        try await authenticate(connection, timeout: timeout)
    }

    /// Whether the mechanism can sign a connection in again when the server asks.
    var supportsReauthentication: Bool { mechanism == .oidc && oidc != nil }

    /// The speculative sign-in for a new connection's `hello`: only with a cached access token and an allowed host, so
    /// it never asks the identity provider for a token.
    func speculativeAuthentication(for address: ServerAddress) async -> SpeculativeAuthentication? {
        guard mechanism == .oidc, let oidc, OIDCAllowedHosts.allows(address.host, patterns: oidc.allowedHosts),
              let token = await oidc.cache.accessToken
        else { return nil }
        var command = Self.saslStart(mechanism: OIDCMessages.mechanismName, payload: OIDCMessages.jwtStep(token))
        command.append("db", .string(source))
        return SpeculativeAuthentication(command: command, token: token)
    }

    /// Whether the server's answer to a speculative sign-in says the connection is signed in. When it doesn't, the
    /// token stays cached and the connection signs in the usual way (authentication spec).
    func acceptSpeculativeReply(_ reply: BSONDocument?, for speculative: SpeculativeAuthentication, on connection: WireConnection) -> Bool {
        guard let reply, reply["done"]?.flag == true else { return false }
        connection.oidcAccessToken.set(speculative.token)
        return true
    }

    // MARK: Steps

    /// One `saslStart` with the token. True when the server signed the connection in; false when it refused the token
    /// (AuthenticationFailed), so the caller drops it. Any other error is thrown.
    private func oidcOneStep(_ token: OIDCToken, on connection: WireConnection, timeout: Duration?) async throws -> Bool {
        connection.oidcAccessToken.set(token)
        do {
            let reply = try await run(Self.saslStart(mechanism: OIDCMessages.mechanismName, payload: OIDCMessages.jwtStep(token)), on: connection, timeout: timeout)
            guard reply["done"]?.flag == true else {
                throw DatabaseError.connection(message: "\(connection.address) didn’t finish the identity provider sign-in.")
            }
            return true
        } catch let refusal as ServerError where refusal.code == DatabaseError.authenticationFailedCode {
            connection.oidcAccessToken.set(nil)
            return false
        }
    }

    private func oidcTwoStep(on connection: WireConnection, timeout: Duration?, context: OIDCSignInContext) async throws {
        let first = try await run(
            Self.saslStart(mechanism: OIDCMessages.mechanismName, payload: OIDCMessages.principalStep(username: username)), on: connection, timeout: timeout
        )
        guard first["done"]?.flag != true else {
            throw DatabaseError.connection(message: "\(connection.address) ended the identity provider sign-in before it began.")
        }
        let conversationID = first["conversationId"] ?? .int32(1)
        let provider = try OIDCProviderInfo(idpInfo: Self.binaryPayload(first, address: connection.address))
        guard provider.clientID != nil else { throw OIDCAuthenticationError.noClientID }
        let token = try await context.cache.signedIn(with: provider, using: context.flow)
        connection.oidcAccessToken.set(token)
        let reply: BSONDocument
        do {
            reply = try await run(CommandBuilder.saslContinue(conversationID: conversationID, payload: OIDCMessages.jwtStep(token)), on: connection, timeout: timeout)
        } catch let refusal as ServerError where refusal.code == DatabaseError.authenticationFailedCode {
            // The refusal is the person's to see (authentication spec); the token isn't kept for the next connection.
            await context.cache.invalidate(token)
            connection.oidcAccessToken.set(nil)
            throw refusal
        }
        guard reply["done"]?.flag == true else {
            throw DatabaseError.connection(message: "\(connection.address) didn’t finish the identity provider sign-in.")
        }
    }

    private func checkAllowed(_ address: ServerAddress, _ oidc: OIDCSignInContext) throws(OIDCAuthenticationError) {
        guard OIDCAllowedHosts.allows(address.host, patterns: oidc.allowedHosts) else { throw .hostNotAllowed(address.host) }
    }
}
