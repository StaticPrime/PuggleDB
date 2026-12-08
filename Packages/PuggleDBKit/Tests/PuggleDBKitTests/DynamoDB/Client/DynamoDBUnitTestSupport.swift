import Foundation
@testable import PuggleDBKit

/// What DynamoDB's unit suites share: a connection to DynamoDB local's address that never reaches the network, an
/// exchange that answers from a script and records what it was asked, keys that count their refusals, and a client
/// whose waits are recorded instead of slept.
enum DynamoDBUnitTest {
    /// The keys the suites sign with.
    static let keys = AWSCredentials(accessKeyID: "AKIAPUGGLEDBDDB00001", secretAccessKey: "PuggleDBDynamoDBUnitTestSecret000000001")

    /// A DynamoDB local connection, whose requests go to http://localhost:8000 signed for us-east-1: no AWS host, so the
    /// AWS test hook other suites hold never moves them.
    static func localProfile(isReadOnly: Bool = false, maxAttempts: Int = 4) -> DynamoDBProfile {
        DynamoDBProfile(name: "Unit", deployment: .local, aws: AWSConnectionSettings(keys: .accessKey(accessKeyID: keys.accessKeyID)),
                        isReadOnly: isReadOnly, maxAttempts: maxAttempts)
    }

    /// A client of `profile` whose requests `exchange` answers, with its waits recorded in `waits`.
    static func client(_ exchange: DynamoDBScriptedExchange, profile: DynamoDBProfile = localProfile(),
                       credentials: any AWSCredentialsProviding = DynamoDBCountingKeys(), waits: LockedValue<[Duration]> = LockedValue([])) -> DynamoDBClient {
        var client = DynamoDBClient(profile: profile, credentials: credentials, transport: .exchange(exchange))
        client.now = { Date(timeIntervalSince1970: 1_796_601_600) }
        client.sleep = { duration in waits.withLock { $0.append(duration) } }
        return client
    }

    /// A JSON object's text as a dictionary, for comparing bodies whatever their spacing.
    static func object(_ data: Data) -> NSDictionary? {
        (try? JSONSerialization.jsonObject(with: data)) as? NSDictionary
    }

    /// A JSON object's text as a dictionary.
    static func object(_ text: String) -> NSDictionary? {
        object(Data(text.utf8))
    }
}

/// An exchange that answers each request with the next reply of its script (the last one again once the script runs
/// out), or with a closure, and records every request.
final class DynamoDBScriptedExchange: DynamoDBExchange {
    private let script: LockedValue<[Result<DynamoDBExchangeReply, DynamoDBTransport.Unreachable>]>
    private let respond: (@Sendable (DynamoDBExchangeRequest) async throws -> DynamoDBExchangeReply)?
    private let log = LockedValue<[DynamoDBExchangeRequest]>([])

    init(_ replies: [DynamoDBExchangeReply]) {
        script = LockedValue(replies.map { .success($0) })
        respond = nil
    }

    init(script: [Result<DynamoDBExchangeReply, DynamoDBTransport.Unreachable>]) {
        self.script = LockedValue(script)
        respond = nil
    }

    init(_ respond: @escaping @Sendable (DynamoDBExchangeRequest) async throws -> DynamoDBExchangeReply) {
        script = LockedValue([])
        self.respond = respond
    }

    /// Every request, in order.
    var requests: [DynamoDBExchangeRequest] { log.value }

    /// The operations asked for, in order.
    var operations: [String] { log.value.map(\.operation) }

    func answer(_ request: DynamoDBExchangeRequest) async throws -> DynamoDBExchangeReply {
        log.withLock { $0.append(request) }
        if let respond { return try await respond(request) }
        let next = script.withLock { script -> Result<DynamoDBExchangeReply, DynamoDBTransport.Unreachable>? in
            guard let first = script.first else { return nil }
            if script.count > 1 { script.removeFirst() }
            return first
        }
        guard let next else { return .json("{}") }
        return try next.get()
    }
}

/// Static keys that count how often AWS refused them.
final class DynamoDBCountingKeys: AWSCredentialsProviding {
    private let keys: AWSCredentials
    private let refusals = LockedValue(0)
    private let account: String?

    init(_ keys: AWSCredentials = DynamoDBUnitTest.keys, accountID: String? = nil) {
        self.keys = keys
        account = accountID
    }

    /// How many times `refused()` was called.
    var refusedCount: Int { refusals.value }

    func credentials() async throws -> AWSCredentials { keys }

    func refused() async {
        refusals.withLock { $0 += 1 }
    }

    func accountID() async -> String? { account }
}

extension DynamoDBExchangeReply {
    /// A JSON reply with its body's CRC-32 in `x-amz-crc32`, as DynamoDB sends it.
    static func checked(_ text: String, crc: String? = nil) -> DynamoDBExchangeReply {
        var reply = DynamoDBExchangeReply.json(text)
        var checksum = CRC32()
        checksum.update(Array(reply.body))
        reply.headers["x-amz-crc32"] = crc ?? String(checksum.value)
        return reply
    }

    /// An error with more members after `message` (`"CancellationReasons":[…]`), as DynamoDB sends one.
    static func error(_ code: String, _ message: String, status: Int = 400, extra: String) -> DynamoDBExchangeReply {
        let text = #"{"__type":"com.amazonaws.dynamodb.v20120810#"# + code + #"","message":""# + message + "\"," + extra + "}"
        return DynamoDBExchangeReply.json(text, status: status)
    }
}
