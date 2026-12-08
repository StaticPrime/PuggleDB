import Foundation

/// Why one action of a transaction cancelled it, or "None" for an action that didn't: `TransactionCanceledException`'s
/// `CancellationReasons`, one per action in the order they were sent.
public struct DynamoDBCancellationReason: Hashable, Sendable {
    /// "None", "ConditionalCheckFailed", "TransactionConflict", "ValidationError", "ProvisionedThroughputExceeded",
    /// "ThrottlingError", "ItemCollectionSizeLimitExceeded".
    public var code: String
    /// DynamoDB's message for it, when it gave one.
    public var message: String?
    /// The item as it was, when the action asked for it on a failed condition.
    public var item: DynamoDBItem?

    public init(code: String, message: String? = nil, item: DynamoDBItem? = nil) {
        self.code = code
        self.message = message
        self.item = item
    }

    /// The action didn't cancel the transaction. That doesn't mean its condition held: when another action fails
    /// validation, DynamoDB may report "None" for the rest.
    public var isNone: Bool { code == "None" }
}

/// Why DynamoDB throttled a request: the limit (`TableReadProvisionedThroughputExceeded`,
/// `IndexWriteAccountLimitExceeded`…) and the table's or index's ARN.
public struct DynamoDBThrottlingReason: Hashable, Sendable {
    public var reason: String
    public var resource: String

    public init(reason: String, resource: String) {
        self.reason = reason
        self.resource = resource
    }
}

/// An error from a DynamoDB connection's request: one AWS sent back (its code from `__type`, its message, the request's
/// ID, and what came with it: a transaction's cancellation reasons, throttling reasons, the item a failed condition
/// returned), or one PuggleDB found itself (codes starting "PuggleDB.": an endpoint out of reach, a damaged reply).
/// Its description is a sentence for people, in AWS's words where AWS gave them.
public struct DynamoDBError: LocalizedError, Sendable, Hashable {
    /// The error's code with any namespace left out: "ConditionalCheckFailedException", "ValidationException".
    public var code: String
    /// AWS's own message.
    public var message: String
    /// The HTTP status; 0 for an error with no reply.
    public var status: Int
    /// The request's ID (`x-amzn-RequestId`), which AWS support asks for.
    public var requestID: String?
    /// The service the request went to.
    public var service: DynamoDBService
    /// The operation: "GetItem", "TransactWriteItems".
    public var operation: String
    /// The region the request was signed for.
    public var region: String?
    /// A cancelled transaction's reasons, one per action in request order.
    public var cancellationReasons: [DynamoDBCancellationReason]
    /// Why DynamoDB throttled the request.
    public var throttlingReasons: [DynamoDBThrottlingReason]
    /// The item as it was, from a failed condition that asked for it (`ConditionalCheckFailedException.Item`).
    public var item: DynamoDBItem?
    /// The reply's body as it came.
    public var body: Data?

    public init(code: String, message: String, status: Int = 0, requestID: String? = nil, service: DynamoDBService = .dynamoDB, operation: String = "",
                region: String? = nil, cancellationReasons: [DynamoDBCancellationReason] = [], throttlingReasons: [DynamoDBThrottlingReason] = [],
                item: DynamoDBItem? = nil, body: Data? = nil) {
        self.code = code
        self.message = message
        self.status = status
        self.requestID = requestID
        self.service = service
        self.operation = operation
        self.region = region
        self.cancellationReasons = cancellationReasons
        self.throttlingReasons = throttlingReasons
        self.item = item
        self.body = body
    }

    // MARK: PuggleDB's own

    /// What the codes of errors PuggleDB finds itself start with.
    public static let ownPrefix = "PuggleDB."

    /// No reply came: the endpoint couldn't be reached, or the connection dropped. `isTransient` for a timeout or a
    /// dropped connection, which another try may get past.
    static func unreachable(_ description: String, host: String?, isTransient: Bool, service: DynamoDBService, operation: String,
                            region: String?) -> DynamoDBError {
        var reason = description.trimmingCharacters(in: .whitespacesAndNewlines)
        if !reason.hasSuffix(".") { reason += "." }
        return DynamoDBError(code: ownPrefix + (isTransient ? "ConnectionLost" : "Unreachable"),
                             message: "PuggleDB couldn’t reach \(service.displayName) at \(host ?? "its endpoint"): \(reason)", service: service,
                             operation: operation, region: region)
    }

    /// The reply's `x-amz-crc32` doesn't match its body: it was damaged on the way.
    static func damagedReply(service: DynamoDBService, operation: String, region: String?, status: Int, requestID: String?) -> DynamoDBError {
        DynamoDBError(code: ownPrefix + "DamagedReply", message: "\(service.displayName)’s reply to \(operation) was damaged on the way.",
                      status: status, requestID: requestID, service: service, operation: operation, region: region)
    }

    /// A reply PuggleDB couldn't read.
    static func unreadableReply(service: DynamoDBService, operation: String, region: String?, status: Int, detail: String? = nil) -> DynamoDBError {
        DynamoDBError(code: ownPrefix + "UnreadableReply",
                      message: "\(service.displayName)’s reply to \(operation) couldn’t be read" + (detail.map { ": " + $0 } ?? "."),
                      status: status, service: service, operation: operation, region: region)
    }

    // MARK: Kinds

    /// AWS refused the keys themselves: unknown, expired, a signature that doesn't match, a clock that's off. A
    /// connection whose keys can be fetched again forgets them and tries once more.
    public var isCredentialFailure: Bool {
        if ["UnrecognizedClientException", "InvalidClientTokenId", "ExpiredTokenException", "ExpiredToken", "MissingAuthenticationTokenException",
            "InvalidAccessKeyId"].contains(code) {
            return true
        }
        return ["InvalidSignatureException", "SignatureDoesNotMatch", "IncompleteSignatureException"].contains(code)
    }

    /// DynamoDB is limiting how fast the request may go; trying again after a wait works, and AWS didn't act on it.
    /// A table's own limit ("Subscriber limit exceeded", `isTableLimit`) isn't throttling: it lasts minutes or more.
    public var isThrottling: Bool {
        status == 429 || (Self.throttlingCodes.contains(code) && !isTableLimit)
    }

    /// A LimitExceededException about a table's own limits, which DynamoDB words "Subscriber limit exceeded: …": another
    /// index while one is being created or deleted ("Only 1 online index can be created or deleted simultaneously per
    /// table"), or a change made too often in a day. It lasts until the index is built or the day moves on, so trying
    /// again after a few seconds can't get past it; DynamoDB's other LimitExceededExceptions (too many table
    /// operations or readers at once) clear by themselves and are tried again.
    public var isTableLimit: Bool {
        code == "LimitExceededException" && message.range(of: "Subscriber limit exceeded", options: .caseInsensitive) != nil
    }

    /// AWS had a problem on its side, or the reply was damaged or lost on the way: a write may or may not have been
    /// applied.
    public var isServerFault: Bool {
        (500..<600).contains(status) || Self.serverFaultCodes.contains(code) || code == Self.ownPrefix + "DamagedReply"
            || code == Self.ownPrefix + "ConnectionLost"
    }

    /// Trying the same request again after a wait may work: throttling, a conflict with a transaction, a problem on
    /// AWS's side, a damaged reply or a dropped connection. Mistakes in the request, failed conditions, cancelled
    /// transactions and refused permissions never are.
    public var isRetryable: Bool {
        isThrottling || isServerFault || Self.conflictCodes.contains(code)
    }

    /// The failed condition of a conditional write.
    public var isConditionFailure: Bool { code == "ConditionalCheckFailedException" }

    /// The table, index or other resource isn't there (or isn't ACTIVE yet).
    public var isNotFound: Bool { code == "ResourceNotFoundException" }

    /// The codes DynamoDB and the services beside it throttle with.
    static let throttlingCodes: Set<String> = ["ThrottlingException", "Throttling", "ProvisionedThroughputExceededException", "RequestLimitExceeded",
                                               "TransactionInProgressException", "LimitExceededException", "TooManyRequestsException",
                                               "ThrottledException", "RequestThrottledException"]
    /// The codes for a problem on AWS's side.
    static let serverFaultCodes: Set<String> = ["InternalServerError", "InternalFailure", "InternalError", "ServiceUnavailable",
                                                "ServiceUnavailableException", "RequestTimeout", "RequestTimeoutException"]
    /// The codes for a conflict that clears by itself: another transaction on the item, a replica's write.
    static let conflictCodes: Set<String> = ["TransactionConflictException", "ReplicatedWriteConflictException"]

    // MARK: The sentence

    /// What went wrong, in a sentence, with AWS's words where it gave them.
    public var errorDescription: String? {
        if code.hasPrefix(Self.ownPrefix) { return Self.sentence(message) }
        switch code {
        case "ConditionalCheckFailedException":
            return "The condition wasn’t met, so DynamoDB changed nothing" + Self.quoted(message) + "."
        case "TransactionCanceledException":
            return "DynamoDB cancelled the transaction, so none of its changes were made" + cancellationSummary + "."
        case "ResourceNotFoundException":
            return "DynamoDB couldn’t find what the request named" + Self.quoted(message) + ". Check the name and the region; a table that was "
                + "just created can be used once it’s ACTIVE."
        case "ValidationException":
            return "DynamoDB refused the request: " + Self.sentence(message.isEmpty ? "it isn’t valid" : message)
        case "TransactionConflictException":
            return "Another transaction is changing the item, so DynamoDB refused the request" + Self.quoted(message) + ". Try again."
        case "DuplicateItemException", "DuplicateItem":
            // AWS's code for a PartiQL INSERT of a key that's taken; DynamoDB local answers "DuplicateItem".
            return "An item with that key already exists" + Self.quoted(message) + "."
        case "ItemCollectionSizeLimitExceededException":
            return "The items with that partition key are over 10 GB together, which a table with a local secondary index allows no more of"
                + Self.quoted(message) + "."
        case "ResourceInUseException":
            return "DynamoDB can’t do that right now: the table or index is being created, changed or deleted, or the name is taken"
                + Self.quoted(message) + "."
        case "IdempotentParameterMismatchException":
            return "DynamoDB refused the transaction: its token was used in the last 10 minutes for a different one" + Self.quoted(message) + "."
        default:
            break
        }
        if isThrottling {
            let reasons = throttlingReasons.isEmpty ? "" : " (" + throttlingReasons.map(\.reason).joined(separator: ", ") + ")"
            return "\(service.displayName) is throttling these requests\(reasons), and they still didn’t go through after several tries"
                + Self.quoted(message) + ". Wait a little, then try again."
        }
        let aws = AWSServiceError(code: code, message: message, requestID: requestID, status: status,
                                  action: operation.isEmpty ? nil : service.action(operation), region: region)
        if aws.isCredentialFailure || aws.isAccessDenied { return aws.errorDescription }
        if isServerFault {
            return "\(service.displayName) couldn’t answer just now (\(code)). Try again in a moment."
        }
        if message.isEmpty { return "\(service.displayName) refused the request (\(code))." }
        return "\(service.displayName) refused the request: " + Self.sentence(message)
    }

    /// ": action 2 failed its condition; action 3 failed (TransactionConflict): …", naming the actions that cancelled it,
    /// or AWS's message when it named none.
    private var cancellationSummary: String {
        let failed = cancellationReasons.enumerated().filter { !$0.element.isNone }
        guard !failed.isEmpty else { return Self.quoted(message) }
        let parts = failed.prefix(5).map { index, reason in
            "action \(index + 1) " + (reason.code == "ConditionalCheckFailed" ? "failed its condition" : "failed (\(reason.code))")
                + (reason.message.map { ": " + $0 } ?? "")
        }
        let more = failed.count > 5 ? " and \(failed.count - 5) more" : ""
        return ": " + parts.joined(separator: "; ") + more
    }

    /// " (AWS said: “…”)", or nothing for an empty message.
    static func quoted(_ message: String) -> String {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let short = trimmed.count > 300 ? String(trimmed.prefix(300)) + "…" : trimmed
        return " (AWS said: “\(short)”)"
    }

    /// The text trimmed, ending with a period.
    static func sentence(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = trimmed.last else { return trimmed }
        return ".!?…”".contains(last) ? trimmed : trimmed + "."
    }

    // MARK: Reading replies

    /// The error in a reply that isn't 2xx: the code from `__type` (else the body's `code`, else `x-amzn-ErrorType`,
    /// else one made from the status), the message from `message` or `Message`, and what came with it.
    init(status: Int, headers: [String: String], body: Data, service: DynamoDBService, operation: String, region: String?) {
        var code = ""
        var message = ""
        var reasons: [DynamoDBCancellationReason] = []
        var throttling: [DynamoDBThrottlingReason] = []
        var item: DynamoDBItem?
        if let json = try? DynamoDBJSON.parse(body), case .object = json {
            code = AWSServiceError.cleanedCode(json.wireMember("__type")?.wireString ?? json.wireMember("code")?.wireString ?? "")
            message = json.wireMember("message")?.wireString ?? json.wireMember("Message")?.wireString ?? ""
            for entry in json.wireMember("CancellationReasons")?.wireArray ?? [] {
                reasons.append(DynamoDBCancellationReason(code: entry.wireMember("Code")?.wireString ?? "None",
                                                          message: entry.wireMember("Message")?.wireString,
                                                          item: entry.wireMember("Item").flatMap { try? DynamoDBJSON.item($0, path: "") }))
            }
            for entry in (json.wireMember("ThrottlingReasons") ?? json.wireMember("throttlingReasons"))?.wireArray ?? [] {
                throttling.append(DynamoDBThrottlingReason(reason: entry.wireMember("reason")?.wireString ?? "",
                                                           resource: entry.wireMember("resource")?.wireString ?? ""))
            }
            item = json.wireMember("Item").flatMap { try? DynamoDBJSON.item($0, path: "") }
        }
        if code.isEmpty, let type = headers["x-amzn-errortype"] { code = AWSServiceError.cleanedCode(type) }
        if code.isEmpty {
            code = switch status {
            case 403: "AccessDeniedException"
            case 413: "RequestEntityTooLargeException"
            case 429: "ThrottlingException"
            case 500..<600: "ServiceUnavailable"
            default: "HTTP\(status)"
            }
        }
        let requestID = headers["x-amzn-requestid"].flatMap { $0.isEmpty ? nil : $0 }
        self.init(code: code, message: message, status: status, requestID: requestID, service: service, operation: operation, region: region,
                  cancellationReasons: reasons, throttlingReasons: throttling, item: item, body: body)
    }
}
