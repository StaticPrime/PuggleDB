import CommonCrypto
import CryptoKit
import Foundation

/// A user of the sample server, who signs in with SCRAM like a MongoDB user.
public struct SampleUser: Hashable, Sendable {
    public enum Mechanism: String, Hashable, Sendable, CaseIterable {
        case scramSHA1 = "SCRAM-SHA-1"
        case scramSHA256 = "SCRAM-SHA-256"
    }

    public var username: String
    public var password: String
    /// The database the user signs in against (the connection's `authSource`).
    public var database: String
    /// The mechanisms the user has credentials for. Both by default, as MongoDB creates users.
    public var mechanisms: [Mechanism]
    /// The roles `usersInfo` lists for the user. The sample server doesn't enforce them: a signed-in user may do
    /// anything.
    public var roles: [RoleName]

    public init(username: String, password: String, database: String = "admin", mechanisms: [Mechanism] = [.scramSHA256, .scramSHA1],
                roles: [RoleName] = []) {
        self.username = username
        self.password = password
        self.database = database
        self.mechanisms = mechanisms
        self.roles = roles
    }
}

/// What the server keeps for one mechanism: the salt and iteration count it sends, and the keys that check a proof.
/// The password itself is never kept.
struct ScramCredential: Sendable {
    let salt: [UInt8]
    let iterations: Int
    let storedKey: [UInt8]
    let serverKey: [UInt8]
}

/// A user as the server stores them: the credentials that check a sign-in, and what `usersInfo` shows.
struct StoredUser: Sendable {
    let username: String
    let database: String
    var credentials: [SampleUser.Mechanism: ScramCredential]
    var roles: [RoleName]
    var customData: BSONDocument?
    /// As `createUser` or `updateUser` gave them: `{ clientSource, serverAddress }` documents.
    var authenticationRestrictions: [BSONDocument]
    let userID: UUID

    init(_ user: SampleUser) {
        self.init(username: user.username, database: user.database, password: user.password, mechanisms: user.mechanisms, roles: user.roles)
    }

    init(username: String, database: String, password: String?, mechanisms: [SampleUser.Mechanism], roles: [RoleName],
         customData: BSONDocument? = nil, authenticationRestrictions: [BSONDocument] = []) {
        self.username = username
        self.database = database
        credentials = [:]
        self.roles = roles
        self.customData = customData
        self.authenticationRestrictions = authenticationRestrictions
        userID = InMemoryMongoServer.uuid(for: "user|\(database).\(username)")
        if let password { setPassword(password, mechanisms: mechanisms) }
    }

    /// Derives the mechanisms' credentials from the password, replacing any the user had.
    mutating func setPassword(_ password: String, mechanisms: [SampleUser.Mechanism]) {
        credentials = [:]
        for mechanism in mechanisms {
            credentials[mechanism] = Scram.credential(username: username, password: password, database: database, mechanism: mechanism)
        }
    }

    /// The mechanisms the user has credentials for, in MongoDB's order (SCRAM-SHA-1 first).
    var mechanisms: [SampleUser.Mechanism] {
        SampleUser.Mechanism.allCases.filter { credentials[$0] != nil }
    }
}

/// SCRAM-SHA-1 and SCRAM-SHA-256 (RFC 5802, RFC 7677) as MongoDB runs them: SHA-1 hashes MongoDB's password digest
/// (`MD5("user:mongo:password")` in hex), SHA-256 the password itself after SASLprep.
enum Scram {
    /// MongoDB's default iteration counts.
    static func iterations(_ mechanism: SampleUser.Mechanism) -> Int {
        mechanism == .scramSHA1 ? 10_000 : 15_000
    }

    static func credential(username: String, password: String, database: String, mechanism: SampleUser.Mechanism) -> ScramCredential {
        // A fixed salt per user, so the server's first message is the same on every run (tests depend on it).
        let saltLength = mechanism == .scramSHA1 ? 16 : 28
        let salt = Array(SHA256.hash(data: Data("puggledb sample salt|\(database)|\(username)|\(mechanism.rawValue)".utf8))).prefix(saltLength)
        let iterations = iterations(mechanism)
        let salted = saltedPassword(mechanism, password: password, username: username, salt: Array(salt), iterations: iterations)
        let clientKey = hmac(mechanism, key: salted, data: Array("Client Key".utf8))
        return ScramCredential(
            salt: Array(salt),
            iterations: iterations,
            storedKey: hash(mechanism, clientKey),
            serverKey: hmac(mechanism, key: salted, data: Array("Server Key".utf8))
        )
    }

    /// The password as the mechanism hashes it.
    static func normalizedPassword(_ mechanism: SampleUser.Mechanism, password: String, username: String) -> [UInt8] {
        switch mechanism {
        case .scramSHA1:
            let digest = Insecure.MD5.hash(data: Data("\(username):mongo:\(password)".utf8))
            return Array(HexCoding.encode(Array(digest)).utf8)
        case .scramSHA256:
            // SASLprep, as far as it matters for passwords: compatibility normalization (NFKC).
            return Array(password.precomposedStringWithCompatibilityMapping.utf8)
        }
    }

    static func saltedPassword(_ mechanism: SampleUser.Mechanism, password: String, username: String, salt: [UInt8], iterations: Int) -> [UInt8] {
        let normalized = normalizedPassword(mechanism, password: password, username: username)
        var derived = [UInt8](repeating: 0, count: mechanism == .scramSHA1 ? 20 : 32)
        let algorithm = CCPseudoRandomAlgorithm(mechanism == .scramSHA1 ? kCCPRFHmacAlgSHA1 : kCCPRFHmacAlgSHA256)
        let passwordCharacters = normalized.map { CChar(bitPattern: $0) }
        let derivedCount = derived.count
        _ = derived.withUnsafeMutableBufferPointer { output in
            CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), passwordCharacters, passwordCharacters.count, salt, salt.count,
                                 algorithm, UInt32(iterations), output.baseAddress, derivedCount)
        }
        return derived
    }

    static func hmac(_ mechanism: SampleUser.Mechanism, key: [UInt8], data: [UInt8]) -> [UInt8] {
        let symmetricKey = SymmetricKey(data: key)
        switch mechanism {
        case .scramSHA1: return Array(HMAC<Insecure.SHA1>.authenticationCode(for: data, using: symmetricKey))
        case .scramSHA256: return Array(HMAC<SHA256>.authenticationCode(for: data, using: symmetricKey))
        }
    }

    static func hash(_ mechanism: SampleUser.Mechanism, _ data: [UInt8]) -> [UInt8] {
        switch mechanism {
        case .scramSHA1: Array(Insecure.SHA1.hash(data: data))
        case .scramSHA256: Array(SHA256.hash(data: data))
        }
    }

    /// The comma-separated `name=value` attributes of a SCRAM message.
    static func attributes(_ message: String) -> [(name: Character, value: String)] {
        message.split(separator: ",", omittingEmptySubsequences: false).compactMap { part in
            guard part.count >= 2, let name = part.first, part[part.index(after: part.startIndex)] == "=" else { return nil }
            return (name, String(part.dropFirst(2)))
        }
    }

    /// A SCRAM `saslname`: "=2C" is a comma and "=3D" an equals sign.
    static func decodeName(_ name: String) -> String {
        name.replacingOccurrences(of: "=2C", with: ",").replacingOccurrences(of: "=3D", with: "=")
    }
}

/// A sign-in in progress, between `saslStart` and its last `saslContinue`.
struct ScramConversation: Sendable {
    let id: Int32
    let connectionID: Int
    let mechanism: SampleUser.Mechanism
    let user: StoredUser
    let gs2Header: String
    let clientFirstBare: String
    let serverFirst: String
    let nonce: String
    let skipsEmptyExchange: Bool
    /// The proof checked out; only the client's empty last message is left.
    var awaitsEmptyMessage = false
}

extension InMemoryMongoServer {
    /// Commands a connection may run before it signs in, when the server has users.
    static let commandsAllowedBeforeAuthentication: Set<String> = [
        "hello", "isMaster", "ismaster", "saslStart", "saslContinue", "ping", "buildInfo", "buildinfo", "logout",
        "endSessions", "connectionStatus", "whatsmyuri", "getnonce",
    ]

    /// `saslStart`: checks the mechanism and user, and answers with the salt, iteration count and combined nonce.
    func saslStart(_ command: BSONDocument, database: String, connectionID: Int) throws(ServerError) -> BSONDocument {
        guard case .string(let mechanismName)? = command["mechanism"] else {
            throw .failedToParse("BSON field 'saslStart.mechanism' is missing but a required field")
        }
        guard let mechanism = SampleUser.Mechanism(rawValue: mechanismName) else {
            throw ServerError(code: 334, codeName: "MechanismUnavailable", message: "Received authentication for mechanism \(mechanismName) which is not enabled")
        }
        let clientFirst = try Self.payloadText(command["payload"])
        // gs2-header: "n,," or "y,," (no channel binding), optionally with an authorization identity.
        let parts = clientFirst.split(separator: ",", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "n" || parts[0] == "y" else {
            throw ServerError(code: 17, codeName: "ProtocolError", message: "Incorrect SCRAM client|server first message: \(clientFirst)")
        }
        let gs2Header = String(parts[0]) + "," + String(parts[1]) + ","
        let clientFirstBare = String(parts[2])
        let attributes = Scram.attributes(clientFirstBare)
        guard let name = attributes.first(where: { $0.name == "n" })?.value,
              let clientNonce = attributes.first(where: { $0.name == "r" })?.value, !clientNonce.isEmpty else {
            throw ServerError(code: 17, codeName: "ProtocolError", message: "Incorrect SCRAM client|server first message: \(clientFirst)")
        }
        let username = Scram.decodeName(name)
        guard let user = users["\(database).\(username)"] else { throw .authenticationFailed() }
        guard let credential = user.credentials[mechanism] else {
            throw ServerError(code: 334, codeName: "MechanismUnavailable", message: "Unable to use \(mechanism.rawValue) based authentication for user without any \(mechanism.rawValue) credentials registered")
        }
        let nonce = clientNonce + makeServerNonce()
        let serverFirst = "r=\(nonce),s=\(Data(credential.salt).base64EncodedString()),i=\(credential.iterations)"
        nextConversationID &+= 1
        var skipsEmptyExchange = false
        if case .document(let options)? = command["options"], let skip = options["skipEmptyExchange"] {
            skipsEmptyExchange = skip.isTruthyQueryFlag
        }
        conversations[nextConversationID] = ScramConversation(
            id: nextConversationID, connectionID: connectionID, mechanism: mechanism, user: user, gs2Header: gs2Header,
            clientFirstBare: clientFirstBare, serverFirst: serverFirst, nonce: nonce, skipsEmptyExchange: skipsEmptyExchange
        )
        return [
            "conversationId": .int32(nextConversationID),
            "done": .bool(false),
            "payload": .binary(BSONBinary(subtype: 0, data: Data(serverFirst.utf8))),
            "ok": .double(1),
        ]
    }

    /// `saslContinue`: checks the client's proof and answers with the server's signature, or ends the conversation.
    func saslContinue(_ command: BSONDocument, connectionID: Int) throws(ServerError) -> BSONDocument {
        guard let idValue = command["conversationId"], let id = idValue.exactInteger.flatMap({ Int32(exactly: $0) }),
              var conversation = conversations[id], conversation.connectionID == connectionID else {
            throw ServerError(code: 17, codeName: "ProtocolError", message: "No SASL session state found")
        }
        let message = try Self.payloadText(command["payload"])
        if conversation.awaitsEmptyMessage {
            conversations[id] = nil
            return ["conversationId": .int32(id), "done": .bool(true), "payload": .binary(BSONBinary(subtype: 0, data: Data())), "ok": .double(1)]
        }
        conversations[id] = nil
        guard let proofRange = message.range(of: ",p=") else { throw .authenticationFailed() }
        let withoutProof = String(message[..<proofRange.lowerBound])
        let attributes = Scram.attributes(message)
        guard let channelBinding = attributes.first(where: { $0.name == "c" })?.value,
              let nonce = attributes.first(where: { $0.name == "r" })?.value,
              let proofText = attributes.first(where: { $0.name == "p" })?.value,
              let proof = Data(base64Encoded: proofText),
              channelBinding == Data(conversation.gs2Header.utf8).base64EncodedString(),
              nonce == conversation.nonce,
              let credential = conversation.user.credentials[conversation.mechanism] else {
            throw .authenticationFailed()
        }
        let authMessage = Array((conversation.clientFirstBare + "," + conversation.serverFirst + "," + withoutProof).utf8)
        let clientSignature = Scram.hmac(conversation.mechanism, key: credential.storedKey, data: authMessage)
        guard proof.count == clientSignature.count else { throw .authenticationFailed() }
        let clientKey = zip(Array(proof), clientSignature).map { $0 ^ $1 }
        guard Scram.hash(conversation.mechanism, clientKey) == credential.storedKey else { throw .authenticationFailed() }
        let serverSignature = Scram.hmac(conversation.mechanism, key: credential.serverKey, data: authMessage)
        var state = connections[connectionID] ?? ConnectionState()
        state.user = (conversation.user.database, conversation.user.username)
        connections[connectionID] = state
        let payload = BSONValue.binary(BSONBinary(subtype: 0, data: Data("v=\(Data(serverSignature).base64EncodedString())".utf8)))
        if conversation.skipsEmptyExchange {
            return ["conversationId": .int32(id), "done": .bool(true), "payload": payload, "ok": .double(1)]
        }
        conversation.awaitsEmptyMessage = true
        conversations[id] = conversation
        return ["conversationId": .int32(id), "done": .bool(false), "payload": payload, "ok": .double(1)]
    }

    private static func payloadText(_ payload: BSONValue?) throws(ServerError) -> String {
        switch payload {
        case .binary(let binary)?: return String(decoding: binary.data, as: UTF8.self)
        case .string(let string)?: return string
        default: throw .failedToParse("BSON field 'payload' is missing but a required field")
        }
    }

    private func makeServerNonce() -> String {
        if let generator = configuration.nonceGenerator { return generator() }
        var generator = SystemRandomNumberGenerator()
        let bytes = (0..<24).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
        return Data(bytes).base64EncodedString()
    }
}
