import CryptoKit
import Foundation

/// The client side of SCRAM-SHA-256 as PostgreSQL runs it (RFC 5802, RFC 7677), with or without channel binding
/// (SCRAM-SHA-256-PLUS, RFC 5929's `tls-server-end-point`). The user name in the first message is left empty: the
/// server takes the one from the startup message.
///
///     client-first:  <gs2 header>n=,r=<client nonce>
///     server-first:  r=<client nonce + server nonce>,s=<salt>,i=<iterations>
///     client-final:  c=<base64 of gs2 header + binding data>,r=<nonce>,p=<proof>
///     server-final:  v=<server signature>
struct PGSCRAMClient {
    /// How the client takes part in channel binding: the GS2 header's flag.
    enum Binding: Hashable, Sendable {
        /// `n`: the client doesn't bind (no TLS, or binding is off).
        case none
        /// `y`: the client could bind, but the server offered no -PLUS mechanism; a server that did offer one will
        /// refuse it, which catches a man in the middle who removed it.
        case unsupportedByServer
        /// `p=tls-server-end-point`, with the certificate's hash.
        case endPoint([UInt8])
    }

    enum Failure: Error, Hashable, Sendable {
        case malformedServerMessage(String)
        case nonceMismatch
        case tooFewIterations(Int)
        case serverError(String)
        case serverSignatureMismatch
    }

    let binding: Binding
    private let preparedPassword: String
    private let username: String
    private let clientNonce: String
    private let cache: SaltedPasswordCache?
    private var expectedServerSignature: [UInt8]?
    private var clientFirstBare: String { "n=\(SCRAMConversation.escapedUsername(username)),r=\(clientNonce)" }

    /// - Parameters:
    ///   - password: as typed; SASLprep applies (or the password as typed when SASLprep refuses it, which is what the
    ///     server stored then too).
    ///   - username: empty, as PostgreSQL expects; tests give RFC 7677's.
    init(password: String, binding: Binding, username: String = "", clientNonce: String = SCRAMConversation.randomNonce(), cache: SaltedPasswordCache? = nil) {
        preparedPassword = SCRAMConversation.preparedPassword(password, username: "", variant: .sha256)
        self.binding = binding
        self.username = username
        self.clientNonce = clientNonce
        self.cache = cache
    }

    var mechanism: String {
        if case .endPoint = binding { "SCRAM-SHA-256-PLUS" } else { "SCRAM-SHA-256" }
    }

    private var gs2Header: String {
        switch binding {
        case .none: "n,,"
        case .unsupportedByServer: "y,,"
        case .endPoint: "p=\(PGChannelBinding.type),,"
        }
    }

    var clientFirstMessage: String { gs2Header + clientFirstBare }

    mutating func clientFinalMessage(serverFirst: String) throws(Failure) -> String {
        let attributes = try Self.attributes(serverFirst)
        guard attributes["m"] == nil else { throw .malformedServerMessage("it requires an extension this client doesn’t know") }
        guard let nonce = attributes["r"], let saltText = attributes["s"], let iterationText = attributes["i"] else {
            throw .malformedServerMessage("it lacks the nonce, salt or iteration count")
        }
        guard nonce.hasPrefix(clientNonce), nonce.count > clientNonce.count else { throw .nonceMismatch }
        guard let salt = Data(base64Encoded: saltText), !salt.isEmpty else { throw .malformedServerMessage("its salt isn’t base64") }
        guard let iterations = Int(iterationText), iterations > 0 else { throw .malformedServerMessage("its iteration count isn’t a number") }
        guard iterations >= SCRAMConversation.minimumIterations else { throw .tooFewIterations(iterations) }

        let saltedPassword = salted(salt: [UInt8](salt), iterations: iterations)
        let clientKey = Self.hmac(saltedPassword, Array("Client Key".utf8))
        let storedKey = Array(SHA256.hash(data: clientKey))
        var bindingInput = Array(gs2Header.utf8)
        if case .endPoint(let hash) = binding { bindingInput += hash }
        let withoutProof = "c=\(Data(bindingInput).base64EncodedString()),r=\(nonce)"
        let authMessage = Array("\(clientFirstBare),\(serverFirst),\(withoutProof)".utf8)
        let clientSignature = Self.hmac(storedKey, authMessage)
        let proof = zip(clientKey, clientSignature).map { $0 ^ $1 }
        let serverKey = Self.hmac(saltedPassword, Array("Server Key".utf8))
        expectedServerSignature = Self.hmac(serverKey, authMessage)
        return withoutProof + ",p=" + Data(proof).base64EncodedString()
    }

    /// Checks the server's proof that it knows the password too.
    func verifyServerFinal(_ serverFinal: String) throws(Failure) {
        let attributes = try Self.attributes(serverFinal)
        if let error = attributes["e"] { throw .serverError(error) }
        guard let signatureText = attributes["v"], let signature = Data(base64Encoded: signatureText) else {
            throw .malformedServerMessage("it lacks the server’s signature")
        }
        guard let expected = expectedServerSignature, [UInt8](signature) == expected else { throw .serverSignatureMismatch }
    }

    private func salted(salt: [UInt8], iterations: Int) -> [UInt8] {
        let key = SaltedPasswordCache.Key(variant: .sha256, password: preparedPassword, salt: salt, iterations: iterations)
        if let cached = cache?.value(for: key) { return cached }
        let value = SCRAMConversation.pbkdf2(password: preparedPassword, salt: salt, iterations: iterations, variant: .sha256)
        cache?.store(value, for: key)
        return value
    }

    private static func hmac(_ key: [UInt8], _ message: [UInt8]) -> [UInt8] {
        Array(HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: key)))
    }

    private static func attributes(_ message: String) throws(Failure) -> [String: String] {
        var attributes: [String: String] = [:]
        for part in message.split(separator: ",", omittingEmptySubsequences: false) {
            guard part.count >= 2, part.dropFirst().first == "=" else { throw .malformedServerMessage("“\(part.prefix(16))” isn’t an attribute") }
            let key = String(part.prefix(1))
            if attributes[key] == nil { attributes[key] = String(part.dropFirst(2)) }
        }
        return attributes
    }
}

/// MD5 password sign-in: `md5` and the hex MD5 of (the hex MD5 of the password and the user name) and the server's
/// salt.
enum PGMD5 {
    static func response(user: String, password: String, salt: [UInt8]) -> String {
        let inner = hex(Insecure.MD5.hash(data: Array((password + user).utf8)))
        return "md5" + hex(Insecure.MD5.hash(data: Array(inner.utf8) + salt))
    }

    private static func hex(_ digest: Insecure.MD5Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}

/// How a connection signed in, for Test Connection and errors.
enum PGSignInMethod: Hashable, Sendable {
    /// The server asked for nothing (`trust`, `peer`, or a TLS client certificate it accepted).
    case none
    case cleartextPassword
    case md5
    case scram(channelBinding: Bool)
    case kerberos
    case awsIAM
    case clientCertificate

    /// "SCRAM-SHA-256", for "Signed in as alice with SCRAM-SHA-256."
    var phrase: String {
        switch self {
        case .none: "no password: the server trusts this connection"
        case .cleartextPassword: "a password"
        case .md5: "MD5"
        case .scram(let binding): binding ? "SCRAM-SHA-256 and channel binding" : "SCRAM-SHA-256"
        case .kerberos: "Kerberos"
        case .awsIAM: "an AWS IAM token"
        case .clientCertificate: "the client certificate"
        }
    }
}

/// Answers the server's authentication requests for one connection, as the profile's sign-in method allows.
final class PGSignInExchange: @unchecked Sendable {
    /// What the profile signs in with, made ready before connecting.
    struct Credentials: Sendable {
        var method: PostgresAuthMethod
        var user: String
        /// The password, or for AWS IAM the token made for this connect.
        var password: String?
        /// For Kerberos: the client, the user principal (empty for the Mac's default ticket) and the service.
        var kerberos: (client: any KerberosClient, principal: String, service: KerberosServicePrincipal)?
        /// `channel_binding`: prefer (the default), require or disable.
        var channelBinding = "prefer"
        var saltedPasswords: SaltedPasswordCache?
    }

    private let credentials: Credentials
    private let serverCertificate: [UInt8]?
    private let usesTLS: Bool
    private var scram: PGSCRAMClient?
    private var kerberos: (any KerberosContext)?
    /// How the connection signed in once the server said OK.
    private(set) var method: PGSignInMethod?

    init(credentials: Credentials, usesTLS: Bool, serverCertificate: [UInt8]?) {
        self.credentials = credentials
        self.usesTLS = usesTLS
        self.serverCertificate = serverCertificate
    }

    /// The message to send for `request`, or nil when there's nothing to send. Throws `DatabaseError.configuration`
    /// with a sentence when the server asks for something the profile can't give.
    func respond(to request: PGAuthenticationRequest, place: String) async throws -> [UInt8]? {
        let user = credentials.user
        switch request {
        case .ok:
            if credentials.channelBinding == "require", method != .scram(channelBinding: true) {
                throw DatabaseError.configuration(message: "The server signed \(user) in without channel binding, which the connection requires (channel_binding=require).")
            }
            if method == nil {
                method = credentials.method == .clientCertificate && usesTLS ? .clientCertificate : PGSignInMethod.none
            }
            return nil
        case .cleartextPassword:
            let password = try passwordForServer(asking: "a password")
            method = credentials.method == .awsIAM ? .awsIAM : .cleartextPassword
            return PGFrontend.password(password)
        case .md5Password(let salt):
            let password = try passwordForServer(asking: "an MD5 password")
            method = .md5
            return PGFrontend.password(PGMD5.response(user: user, password: password, salt: salt))
        case .sasl(let mechanisms):
            return try startSCRAM(mechanisms)
        case .saslContinue(let data):
            guard var client = scram else { throw unexpected("a SCRAM step") }
            do {
                let final = try client.clientFinalMessage(serverFirst: String(decoding: data, as: UTF8.self))
                scram = client
                return PGFrontend.authenticationData(Array(final.utf8))
            } catch {
                throw Self.describe(error, user: user, place: place)
            }
        case .saslFinal(let data):
            guard let client = scram else { throw unexpected("a SCRAM step") }
            do {
                try client.verifyServerFinal(String(decoding: data, as: UTF8.self))
            } catch {
                throw Self.describe(error, user: user, place: place)
            }
            if case .endPoint = client.binding { method = .scram(channelBinding: true) } else { method = .scram(channelBinding: false) }
            return nil
        case .gss, .gssContinue:
            return try await kerberosStep(request)
        case .sspi:
            throw DatabaseError.configuration(message: "\(place) asks for SSPI sign-in, which PuggleDB doesn’t support. Ask for a Kerberos (gss) or password line in pg_hba.conf.")
        case .kerberosV5:
            throw DatabaseError.configuration(message: "\(place) asks for Kerberos V5 sign-in, which PostgreSQL itself stopped supporting long ago. Use GSSAPI (gss) in pg_hba.conf.")
        case .scmCredential:
            throw DatabaseError.configuration(message: "\(place) asks for the Unix credentials of a local socket connection, which PuggleDB doesn’t use.")
        case .digestPassword:
            throw DatabaseError.configuration(message: "\(place) asks for a sign-in method PuggleDB doesn’t know (13).")
        case .identityProviderToken:
            throw DatabaseError.configuration(message: "\(place) asks for a sign-in method PuggleDB doesn’t know (14).")
        case .unknown(let code):
            throw DatabaseError.configuration(message: "\(place) asks for a sign-in method PuggleDB doesn’t know (\(code)).")
        }
    }

    /// The password, when the profile has one to give.
    private func passwordForServer(asking what: String) throws -> String {
        let user = credentials.user
        switch credentials.method {
        case .password:
            guard let password = credentials.password, !password.isEmpty else {
                throw DatabaseError.configuration(message: "The server asks for the password for \(user). Enter it in the connection’s settings.")
            }
            return password
        case .awsIAM:
            // The token works like a password, so it goes only over TLS, whatever the server asks for: the SSL mode
            // prefer goes on without TLS when the server takes none.
            guard usesTLS else {
                throw DatabaseError.configuration(
                    message: "The server took no TLS, and PuggleDB sends an AWS IAM token only over TLS. Turn TLS on in the server’s settings (ssl = on), or choose the SSL mode require to see why it wasn’t used."
                )
            }
            guard let token = credentials.password else { throw DatabaseError.configuration(message: "No AWS IAM token was made for \(user).") }
            return token
        case .none:
            throw DatabaseError.configuration(message: "The server asks for \(what) for \(user). Choose Password as the sign-in method and enter it.")
        case .clientCertificate:
            throw DatabaseError.configuration(
                message: "The server asks for \(what) for \(user) instead of taking the client certificate. Its pg_hba.conf needs a hostssl line with cert for this user."
            )
        case .kerberos:
            throw DatabaseError.configuration(
                message: "The server asks for \(what) for \(user) instead of Kerberos. Its pg_hba.conf needs a gss line for this user, or choose Password as the sign-in method."
            )
        }
    }

    private func startSCRAM(_ mechanisms: [String]) throws -> [UInt8] {
        let user = credentials.user
        guard mechanisms.contains("SCRAM-SHA-256") || mechanisms.contains("SCRAM-SHA-256-PLUS") else {
            let names = mechanisms.isEmpty ? "a SASL mechanism it didn’t name" : mechanisms.joined(separator: ", ")
            throw DatabaseError.configuration(message: "The server asks for sign-in with \(names), which PuggleDB doesn’t support.")
        }
        let password = try passwordForServer(asking: "a SCRAM password")
        let offersPlus = mechanisms.contains("SCRAM-SHA-256-PLUS")
        let hash = serverCertificate.flatMap(PGChannelBinding.endPointHash)
        let binding: PGSCRAMClient.Binding
        if usesTLS, offersPlus, credentials.channelBinding != "disable", let hash {
            binding = .endPoint(hash)
        } else if credentials.channelBinding == "require" {
            throw DatabaseError.configuration(
                message: usesTLS
                    ? "The server doesn’t offer channel binding for \(user), which the connection requires (channel_binding=require)."
                    : "Channel binding needs TLS, which this connection doesn’t use. Choose an SSL mode that encrypts, or remove channel_binding=require."
            )
        } else if usesTLS, credentials.channelBinding != "disable", hash != nil, !mechanisms.contains("SCRAM-SHA-256-PLUS") {
            binding = .unsupportedByServer
        } else {
            binding = .none
        }
        let client = PGSCRAMClient(password: password, binding: binding, cache: credentials.saltedPasswords)
        scram = client
        return PGFrontend.saslInitialResponse(mechanism: client.mechanism, data: Array(client.clientFirstMessage.utf8))
    }

    private func kerberosStep(_ request: PGAuthenticationRequest) async throws -> [UInt8]? {
        let user = credentials.user
        guard credentials.method == .kerberos, let setup = credentials.kerberos else {
            throw DatabaseError.configuration(message: "The server asks for Kerberos (GSSAPI) sign-in for \(user). Choose Kerberos as the sign-in method.")
        }
        // The Mac's default ticket has no name here; the role reads well enough in the sentences.
        let principalName = setup.principal.isEmpty ? user : setup.principal
        do {
            switch request {
            case .gss:
                let context = try setup.client.context(user: setup.principal, service: setup.service)
                kerberos = context
                let token = try await BlockingWork.run { () throws(KerberosError) in try context.step(nil) }
                method = .kerberos
                return PGFrontend.authenticationData(token)
            case .gssContinue(let data):
                guard let context = kerberos else { throw unexpected("a Kerberos step") }
                guard !context.isComplete else { return nil }
                let token = try await BlockingWork.run { () throws(KerberosError) in try context.step(data) }
                return token.isEmpty ? nil : PGFrontend.authenticationData(token)
            default:
                return nil
            }
        } catch let error as KerberosError {
            throw DatabaseError.configuration(message: error.message(user: principalName, service: setup.service))
        }
    }

    private func unexpected(_ what: String) -> DatabaseError {
        .connection(message: "The server sent \(what) PuggleDB didn’t ask for, so it stopped signing in.")
    }

    private static func describe(_ error: PGSCRAMClient.Failure, user: String, place: String) -> DatabaseError {
        switch error {
        case .malformedServerMessage(let reason):
            .connection(message: "\(place) sent a SCRAM message PuggleDB couldn’t read (\(reason)), so it stopped signing in.")
        case .nonceMismatch:
            .connection(message: "\(place) answered SCRAM with a nonce that isn’t this sign-in’s, so PuggleDB stopped signing in.")
        case .tooFewIterations(let count):
            .connection(message: "\(place) asked for only \(count) SCRAM iterations, fewer than the \(SCRAMConversation.minimumIterations) that keep a password safe, so PuggleDB stopped signing in.")
        case .serverError(let text):
            .configuration(message: "The server refused to sign in \(user) (\(text)).")
        case .serverSignatureMismatch:
            .connection(message: "\(place) couldn’t prove it knows \(user)’s password, so PuggleDB stopped signing in. Someone may be posing as the server.")
        }
    }
}
