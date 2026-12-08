import AuroraStandIn
import CryptoKit
import Foundation

/// Who signed a request: the IAM user an account's test keys belong to, or a role session AWS STS or IAM Identity
/// Center's portal gave out.
package struct DynamoDBStandInCaller: Sendable, Hashable {
    /// The account whose resources the request reaches: "123456789012".
    package var account: String
    package var accessKeyID: String
    /// "arn:aws:iam::123456789012:user/puggledb-dynamodb-tester", or "arn:aws:sts::123456789012:assumed-role/…/…".
    package var arn: String
    /// GetCallerIdentity's UserId: "AIDA…" for an IAM user, "AROA…:<session name>" for a role session.
    package var userID: String
    /// Whether it signs with temporary keys (a role session), so AssumeRole with them is role chaining.
    package var isTemporary: Bool

    package init(account: String, accessKeyID: String, arn: String, userID: String, isTemporary: Bool) {
        self.account = account
        self.accessKeyID = accessKeyID
        self.arn = arn
        self.userID = userID
        self.isTemporary = isTemporary
    }

    /// The IAM user `account`'s test keys belong to, with a user ID made from its ARN ("AIDA" and 17 letters and digits).
    package static func user(of account: DynamoDBStandInConfiguration.Account) -> DynamoDBStandInCaller {
        let letters = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
        let id = SHA256.hash(data: Data(("user|" + account.userARN).utf8)).prefix(17).map { letters[Int($0) % letters.count] }
        return DynamoDBStandInCaller(account: account.id, accessKeyID: account.accessKeyID, arn: account.userARN, userID: "AIDA" + String(id),
                                     isTemporary: false)
    }
}

/// One signed request the front hands an owned operation or a service: the request, who signed it, for which region
/// and host, and the front, for DynamoDB local and the run's state.
package struct DynamoDBStandInCall: Sendable {
    package var request: StandInHTTPServer.Request
    /// The credential scope's service: "dynamodb", "monitoring", "kms".
    package var service: String
    /// The X-Amz-Target's prefix and operation: "DynamoDB_20120810" and "CreateBackup"; empty for a request without one.
    package var prefix: String
    package var operation: String
    /// The body as JSON; an empty object when it isn't JSON (a Query-protocol form). A request filter that changes it
    /// has DynamoDB local sent `body` written out again instead of the request's own bytes.
    package var body: DynamoDBStandInJSON {
        didSet { isBodyEdited = true }
    }
    /// Whether a request filter changed `body`.
    package private(set) var isBodyEdited = false
    package var caller: DynamoDBStandInCaller
    /// The credential scope's region.
    package var region: String
    /// The host the signature was made for.
    package var host: String
    /// The `x-amzn-RequestId` the reply gets.
    package var requestID: String
    package var date: Date
    package let front: DynamoDBStandInFront

    package init(request: StandInHTTPServer.Request, service: String, prefix: String, operation: String, body: DynamoDBStandInJSON,
                 caller: DynamoDBStandInCaller, region: String, host: String, requestID: String, date: Date, front: DynamoDBStandInFront) {
        self.request = request
        self.service = service
        self.prefix = prefix
        self.operation = operation
        self.body = body
        self.caller = caller
        self.region = region
        self.host = host
        self.requestID = requestID
        self.date = date
        self.front = front
    }

    /// The X-Amz-Target: "DynamoDB_20120810.CreateBackup".
    package var target: String { prefix.isEmpty ? operation : prefix + "." + operation }
    /// The account whose table another account's caller reaches by its ARN, when that table's resource-based policy
    /// allows it (`DynamoDBStandInResourcePolicies` sets it); nil for the caller's own.
    package var resourceAccount: String?
    /// The account whose tables the request reaches: the caller's, or `resourceAccount`.
    package var account: String { resourceAccount ?? caller.account }
    /// What starts the ARNs of `account`'s resources in the request's region: "arn:aws:dynamodb:us-east-1:123456789012:".
    package var arnPrefix: String { DynamoDBStandInRewrite.arnPrefix(region: region, account: account) }
}

/// An owned operation's reply: its status and JSON body. The front adds `x-amzn-RequestId`, `x-amz-crc32` and the
/// content type.
package struct DynamoDBStandInReply: Sendable {
    package var status: Int
    package var body: Data
    /// The body observers hear when it isn't `body`: DynamoDB local's reply with the ConsumedCapacity (INDEXES) the
    /// front asked for, before what the caller didn't ask for was taken out.
    package var observedBody: Data?

    package init(status: Int = 200, body: Data, observedBody: Data? = nil) {
        self.status = status
        self.body = body
        self.observedBody = observedBody
    }

    /// A 200 reply of `value`.
    package static func json(_ value: DynamoDBStandInJSON, status: Int = 200) -> Self {
        DynamoDBStandInReply(status: status, body: value.data)
    }
}

/// A request a route answered before the signature check: the service and action for the record, and the response.
package struct DynamoDBStandInRouted: Sendable {
    package var service: String
    package var action: String
    package var response: StandInHTTPServer.Response

    package init(service: String, action: String, response: StandInHTTPServer.Response) {
        self.service = service
        self.action = action
        self.response = response
    }
}

/// An operation the stand-in answers itself instead of DynamoDB local. It throws a `DynamoDBStandInError` for an error
/// reply; anything else it throws is answered as DynamoDB's InternalServerError. (Not typed throws: function types
/// with typed throws need macOS 15 at run time, and the package builds for 14.)
package typealias DynamoDBStandInOperation = @Sendable (DynamoDBStandInCall) async throws -> DynamoDBStandInReply
/// A service besides DynamoDB that the stand-in answers, with the whole response in the service's own protocol.
package typealias DynamoDBStandInServiceHandler = @Sendable (DynamoDBStandInCall) async -> StandInHTTPServer.Response
/// A route tried before the signature check: it answers a request it claims (with the request ID the reply should
/// carry) and returns nil for the rest.
package typealias DynamoDBStandInEarlyRoute = @Sendable (DynamoDBStandInFront, StandInHTTPServer.Request, String) async -> DynamoDBStandInRouted?
/// Looks at a DynamoDB or DynamoDB Streams request before it's passed on to DynamoDB local: it may change the call
/// (take out the members its area plays, from `call.body` or `call.request.body`), answer it (return a reply, which
/// DynamoDB local never sees), or refuse it (throw a `DynamoDBStandInError`; anything else it throws is answered as
/// InternalServerError). Returns nil to pass it on. (Plain `throws`, as for operations.)
package typealias DynamoDBStandInRequestFilter = @Sendable (inout DynamoDBStandInCall) async throws -> DynamoDBStandInReply?
/// Hears every DynamoDB or DynamoDB Streams request the signature check took, once it's answered, whatever the answer
/// (passed through, owned, a gap or an error): the call, the reply's status, and its body before the ConsumedCapacity
/// the caller didn't ask for was taken out, so per-table and per-index capacity is there for every operation that
/// reports it.
package typealias DynamoDBStandInObserver = @Sendable (DynamoDBStandInCall, Int, Data) async -> Void
/// Moves an area's timed changes on to now (a backup that's done, a replica that's active): the control endpoint's
/// `POST /_puggledb/settle` and SIGUSR1 run every one.
package typealias DynamoDBStandInSettler = @Sendable (DynamoDBStandInFront, DynamoDBStandInScope) async -> Void
/// A command of the control endpoint: it answers `METHOD /_puggledb/<name>` (a request that carried the run's token).
package typealias DynamoDBStandInControl = @Sendable (DynamoDBStandInFront, StandInHTTPServer.Request) async -> StandInHTTPServer.Response

/// Where the front sends each request: the dispatch tables the rule areas fill in.
///
/// **Hooks for rule areas** (one line each; on merge conflicts keep both sides):
/// - `owned`: add `<Area>.operations` (a `[String: DynamoDBStandInOperation]` keyed by the whole X-Amz-Target,
///   "DynamoDB_20120810.CreateBackup") to the list. An owned operation wins over the gap list and over DynamoDB local.
///   Its handler gets the parsed body and the caller, throws a `DynamoDBStandInError` (from a `DynamoDBStandInRule`)
///   or returns a reply; it reaches DynamoDB local through `call.front.local(…)`, and keeps its state in
///   `call.front.state(<Area>State.self)`.
/// - `services`: add `<Area>.services` (`[String: DynamoDBStandInServiceHandler]` keyed by the signing name:
///   "monitoring", "application-autoscaling", "kms", "kinesis", "dax", "sts", "secretsmanager"). The handler answers in
///   the service's own protocol. A service with no handler is refused with `serviceGap`.
/// - `early`: routes tried before the signature check, for what signs its own way or not at all (Amazon S3, AWS
///   STS's federation calls, IAM Identity Center's OIDC and portal).
/// - `DynamoDBStandInFront.requestFilters`: run in order on a DynamoDB request about to be passed on to DynamoDB local
///   (not on owned operations or gaps); the first reply or error ends it.
/// - `DynamoDBStandInFront.observers`: hear every DynamoDB and DynamoDB Streams request once it's answered.
/// - `DynamoDBStandInOverlay.decorators`: change the table description in DescribeTable's, CreateTable's,
///   UpdateTable's and DeleteTable's replies from DynamoDB local.
/// - `DynamoDBStandInFront.settlers`: move timed changes on, for the control endpoint's settle and SIGUSR1.
/// - `DynamoDBStandInFront.controls`: more control commands, keyed "POST replicate".
/// - `DynamoDBStandInFront.objectStore`: the run's Amazon S3 store, which the embedded fake AWS serves.
package enum DynamoDBStandInRouter {
    /// DynamoDB's X-Amz-Target prefix.
    package static let dynamoDBPrefix = "DynamoDB_20120810"
    /// DynamoDB Streams' X-Amz-Target prefix, answered on the same port as DynamoDB local does.
    package static let streamsPrefix = "DynamoDBStreams_20120810"
    /// The services whose signature errors are named the JSON way.
    package static let jsonServices: Set<String> = ["dynamodb", "monitoring", "application-autoscaling", "kms", "kinesis", "dax", "secretsmanager"]

    /// Operations the stand-in answers itself, by X-Amz-Target: one line per rule area.
    package static let owned: [String: DynamoDBStandInOperation] = merged([
        DynamoDBStandInEndpointsAPI.operations,
        DynamoDBStandInProtection.operations,
        DynamoDBStandInReplication.operations,
        DynamoDBStandInTags.operations,
        DynamoDBStandInResourcePolicies.operations,
    ])

    /// Services besides DynamoDB the stand-in answers, by signing name: one line per rule area.
    package static let services: [String: DynamoDBStandInServiceHandler] = merged([
        DynamoDBStandInIdentity.services,
        DynamoDBStandInReplication.services,
        DynamoDBStandInDAX.services,
        DynamoDBStandInKMS.services,
    ])

    /// Routes tried before the signature check, in order: one line per rule area.
    package static let early: [DynamoDBStandInEarlyRoute] = [
        DynamoDBStandInIdentity.route,
    ]

    /// The operations nobody plays yet, by X-Amz-Target, and what the gap's sentence calls them. An owned operation
    /// wins over its line here, so an area that takes one over doesn't edit this list.
    package static let gaps: [String: String] = {
        var gaps: [String: String] = [:]
        func add(_ what: String, _ operations: [String]) {
            for operation in operations { gaps[dynamoDBPrefix + "." + operation] = what }
        }
        add("tags", ["TagResource", "UntagResource", "ListTagsOfResource"])
        add("on-demand backups", ["CreateBackup", "DeleteBackup", "DescribeBackup", "ListBackups", "RestoreTableFromBackup"])
        add("point-in-time recovery", ["DescribeContinuousBackups", "UpdateContinuousBackups", "RestoreTableToPointInTime"])
        add("exports to Amazon S3", ["ExportTableToPointInTime", "DescribeExport", "ListExports"])
        add("imports from Amazon S3", ["ImportTable", "DescribeImport", "ListImports"])
        add("global tables version 2017.11.29", ["CreateGlobalTable", "UpdateGlobalTable", "DescribeGlobalTable", "ListGlobalTables",
                                                 "DescribeGlobalTableSettings", "UpdateGlobalTableSettings"])
        add("replica auto scaling", ["DescribeTableReplicaAutoScaling", "UpdateTableReplicaAutoScaling"])
        add("Contributor Insights", ["DescribeContributorInsights", "ListContributorInsights", "UpdateContributorInsights"])
        add("Kinesis Data Streams destinations", ["EnableKinesisStreamingDestination", "DisableKinesisStreamingDestination",
                                                  "DescribeKinesisStreamingDestination", "UpdateKinesisStreamingDestination"])
        add("resource-based policies", ["PutResourcePolicy", "GetResourcePolicy", "DeleteResourcePolicy"])
        add("bulk operations", ["StartBulkPutItems", "DescribeBulkOperation", "ListBulkOperations", "CancelBulkOperation"])
        add("vector search", ["SearchVectors"])
        return gaps
    }()

    /// The tables merged, the first line winning a key two lines have.
    private static func merged<Value>(_ tables: [[String: Value]]) -> [String: Value] {
        var merged: [String: Value] = [:]
        for table in tables {
            merged.merge(table) { first, _ in first }
        }
        return merged
    }
}

/// State a rule area keeps for the whole run (backups, replicas, tags), made the first time the area asks for it with
/// `DynamoDBStandInFront.state(_:)`.
package protocol DynamoDBStandInAreaState: AnyObject, Sendable {
    init()
}
