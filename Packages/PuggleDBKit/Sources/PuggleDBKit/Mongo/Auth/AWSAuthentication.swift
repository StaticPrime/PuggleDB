import Foundation
import Security

/// AWS credentials for MONGODB-AWS: an access key ID, its secret access key and, for temporary credentials, a session
/// token. Only the access key ID may be shown, and only its first characters: printing or dumping the credentials
/// never shows the secret access key or the session token.
struct AWSCredentials: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var accessKeyID: String
    var secretAccessKey: String
    var sessionToken: String?

    /// The access key ID's first four characters, which say what kind of key it is ("AKIA…" for a user's, "ASIA…" for
    /// temporary credentials).
    var shortAccessKeyID: String { String(accessKeyID.prefix(4)) + "…" }

    /// The credentials AWS's own tools read from the environment: `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` and
    /// `AWS_SESSION_TOKEN`. Nil unless both of the first two are set.
    static func environment(_ variables: [String: String]) -> AWSCredentials? {
        guard let id = variables["AWS_ACCESS_KEY_ID"], !id.isEmpty, let secret = variables["AWS_SECRET_ACCESS_KEY"], !secret.isEmpty else {
            return nil
        }
        let token = variables["AWS_SESSION_TOKEN"].flatMap { $0.isEmpty ? nil : $0 }
        return AWSCredentials(accessKeyID: id, secretAccessKey: secret, sessionToken: token)
    }

    var description: String {
        let mark = ConnectionString.redactionMark
        return "AWSCredentials(accessKeyID: \(shortAccessKeyID), secretAccessKey: \(mark), sessionToken: \(sessionToken == nil ? "none" : mark))"
    }

    var debugDescription: String { description }

    var customMirror: Mirror { Mirror(self, children: ["description": description]) }
}

/// Where MONGODB-AWS sign-in takes its credentials from.
enum AWSCredentialSource: Hashable, Sendable {
    /// The connection's: the access key ID as the user name, the secret access key as the password, and the session
    /// token from the keychain.
    case connection(AWSCredentials)
    /// The environment's, read again at each sign-in, for a connection that leaves all three empty. A Mac app sees
    /// them only when it's started from a shell that sets them.
    case environment
}

/// The client side of MONGODB-AWS (authentication spec). The server has AWS STS check a `GetCallerIdentity` request
/// the client signed with its AWS credentials, so the secret access key never leaves the Mac; the server's nonce in
/// the signed headers ties the signature to this sign-in.
///
///     client-first:  { r: 32-byte client nonce, p: 110 (ASCII "n": no channel binding) }
///     server-first:  { s: 64-byte server nonce that starts with the client's, h: the STS host }
///     client-final:  { a: Authorization header, d: X-Amz-Date, t: session token when there is one }
struct AWSConversation: Sendable {
    /// Why the exchange can't go on. None quotes a credential.
    enum Failure: Error, Hashable, Sendable {
        case malformedServerMessage(String)
        case nonceMismatch
        case invalidHost
    }

    static let nonceLength = 32
    static let mechanismName = "MONGODB-AWS"
    /// What the signed request asks STS: who signed it.
    static let body = "Action=GetCallerIdentity&Version=2011-06-15"
    /// The gs2-cb-flag: ASCII "n", since the server doesn't do channel binding and older ones fail when it's offered.
    static let channelBindingFlag: Int32 = 110

    let clientNonce: [UInt8]

    /// - Parameter clientNonce: 32 random bytes by default; tests pass the spec's.
    init(clientNonce: [UInt8] = AWSConversation.randomNonce()) {
        self.clientNonce = clientNonce
    }

    /// 32 bytes from the system's cryptographically secure generator, as the spec requires.
    static func randomNonce() -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: nonceLength)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            // SecRandomCopyBytes doesn't fail in practice; the system generator is the fallback.
            var generator = SystemRandomNumberGenerator()
            bytes = bytes.map { _ in UInt8.random(in: .min ... .max, using: &generator) }
        }
        return bytes
    }

    /// `{ r, p }` as BSON.
    var clientFirstMessage: [UInt8] {
        let message: BSONDocument = [
            "r": .binary(BSONBinary(subtype: 0, data: Data(clientNonce))),
            "p": .int32(Self.channelBindingFlag),
        ]
        return (try? message.bsonBytes()) ?? []
    }

    /// Reads the server's nonce and STS host, checks them as the spec requires, and answers with the signed request's
    /// `Authorization` header and date as BSON.
    func clientFinalMessage(serverFirst: [UInt8], credentials: AWSCredentials, date: Date) throws(Failure) -> [UInt8] {
        let (serverNonce, host) = try readServerFirst(serverFirst)
        let request = Self.signedRequest(host: host, serverNonce: serverNonce, sessionToken: credentials.sessionToken, date: date)
        let scope = AWSSignatureV4.Scope(date: date, region: try Self.region(forHost: host), service: "sts")
        let authorization = AWSSignatureV4.authorization(
            for: request, accessKeyID: credentials.accessKeyID, secretAccessKey: credentials.secretAccessKey, scope: scope
        )
        var message: BSONDocument = ["a": .string(authorization), "d": .string(AWSSignatureV4.amzDate(date))]
        if let token = credentials.sessionToken { message.append("t", .string(token)) }
        return (try? message.bsonBytes()) ?? []
    }

    /// The server's nonce (64 bytes, starting with the client's 32) and its STS host.
    func readServerFirst(_ bytes: [UInt8]) throws(Failure) -> (nonce: [UInt8], host: String) {
        let document: BSONDocument
        do {
            document = try BSONDocument(bsonBytes: bytes)
        } catch {
            throw .malformedServerMessage("it isn’t a BSON document")
        }
        guard case .binary(let nonce)? = document["s"], nonce.subtype == 0 else { throw .malformedServerMessage("it has no server nonce") }
        guard case .string(let host)? = document["h"] else { throw .malformedServerMessage("it names no STS host") }
        let nonceBytes = [UInt8](nonce.data)
        guard nonceBytes.count == 2 * Self.nonceLength, nonceBytes.prefix(Self.nonceLength).elementsEqual(clientNonce) else {
            throw .nonceMismatch
        }
        guard Self.isValidHost(host) else { throw .invalidHost }
        return (nonceBytes, host)
    }

    /// The `POST /` to STS that the server forwards, with every header the spec has signed.
    static func signedRequest(host: String, serverNonce: [UInt8], sessionToken: String?, date: Date) -> AWSSignatureV4.Request {
        var headers: [(name: String, value: String)] = [
            ("Content-Type", "application/x-www-form-urlencoded"),
            ("Content-Length", String(body.utf8.count)),
            ("Host", host),
            ("X-Amz-Date", AWSSignatureV4.amzDate(date)),
            ("X-MongoDB-Server-Nonce", Data(serverNonce).base64EncodedString()),
            ("X-MongoDB-GS2-CB-Flag", "n"),
        ]
        if let sessionToken { headers.append(("X-Amz-Security-Token", sessionToken)) }
        return AWSSignatureV4.Request(method: "POST", path: "/", headers: headers, body: Array(body.utf8))
    }

    /// The spec's host rules: 1 to 255 bytes, no empty label, no leading or trailing period. Whitespace and control
    /// characters, which could break the signed headers apart, are refused as well.
    static func isValidHost(_ host: String) -> Bool {
        guard (1...255).contains(host.utf8.count) else { return false }
        guard !host.split(separator: ".", omittingEmptySubsequences: false).contains(where: \.isEmpty) else { return false }
        return !host.unicodeScalars.contains { $0.properties.isWhitespace || $0.properties.generalCategory == .control }
    }

    /// The spec's region rule: `us-east-1` for the global endpoint and for a host without periods, otherwise the
    /// host's second label (`sts.us-west-2.amazonaws.com` is in `us-west-2`).
    static func region(forHost host: String) throws(Failure) -> String {
        guard isValidHost(host) else { throw .invalidHost }
        // The spec's table has the global endpoint in us-east-1; its pseudocode spells it aws.amazonaws.com.
        if host == "sts.amazonaws.com" || host == "aws.amazonaws.com" { return "us-east-1" }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        return labels.count > 1 ? String(labels[1]) : "us-east-1"
    }
}
