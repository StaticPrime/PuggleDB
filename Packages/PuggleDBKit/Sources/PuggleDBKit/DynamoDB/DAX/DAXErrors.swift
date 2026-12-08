import Foundation

/// An error a DAX node sent back instead of a result: its code sequence, its message, and what came with it (the
/// request's ID, DynamoDB's error code, the HTTP status, and for a cancelled transaction its reasons).
///
/// The first code is the error's class: 1 a server error worth trying again, 2 a cluster failure to wait out (finding
/// the nodes again), 3 a server error not worth trying again, 4 the request's own (mapped to DynamoDB's exceptions).
/// Codes `[_, 23, 31, _]` mean the connection's authorization is missing, wrong or expired. The connection stays usable
/// after one of these.
struct DAXServerError: Error, Hashable, Sendable {
    /// One cancelled transaction action's reason as sent: its code, message and the item as it was (bytes of its
    /// attributes besides the key).
    struct Reason: Hashable, Sendable {
        var code: String?
        var message: String?
        var item: [UInt8]?
    }

    var codes: [Int]
    var message: String
    var requestID: String?
    /// DynamoDB's own name for the error, when the node gave one.
    var errorCode: String?
    var status: Int?
    var cancellationReasons: [Reason]

    init(codes: [Int], message: String, requestID: String? = nil, errorCode: String? = nil, status: Int? = nil, cancellationReasons: [Reason] = []) {
        self.codes = codes
        self.message = message
        self.requestID = requestID
        self.errorCode = errorCode
        self.status = status
        self.cancellationReasons = cancellationReasons
    }

    /// The error from its three items: the codes (already read), the message and the details (null or an array).
    init(codes: [Int], message: DAXCBORItem, details: DAXCBORItem) {
        self.codes = codes
        self.message = message.text ?? ""
        cancellationReasons = []
        guard let parts = details.array else { return }
        requestID = parts.count > 0 ? parts[0].text : nil
        errorCode = parts.count > 1 ? parts[1].text : nil
        status = parts.count > 2 ? parts[2].int : nil
        if parts.count > 3, let flat = parts[3].array {
            var index = 0
            while index + 2 < flat.count {
                cancellationReasons.append(Reason(code: flat[index].text, message: flat[index + 1].text, item: flat[index + 2].bytes))
                index += 3
            }
        }
    }

    /// The connection's authorization is missing, wrong or expired: authorize again before the next request.
    var isAuthenticationFailure: Bool {
        codes.count >= 3 && codes[1] == 23 && codes[2] == 31
    }

    /// The error's class: 1 to 4.
    var errorClass: Int { codes.first ?? 0 }

    /// A cluster failure: find the cluster's nodes again before trying again.
    var isClusterFailure: Bool { errorClass == 2 }

    /// Codes after which a write may or may not have been made, so it's never sent again.
    var isAmbiguousWrite: Bool {
        if codes == [1, 37, 38, 53] || codes == [1, 37, 38, 55] { return true }
        return codes.count >= 5 && codes[1] == 37 && codes[3] == 39 && codes[4] == 47
    }

    /// DynamoDB's name for the error: the one the node gave, else the one its codes stand for.
    var exceptionCode: String {
        if let errorCode, !errorCode.isEmpty { return AWSServiceError.cleanedCode(errorCode) }
        if isAuthenticationFailure {
            return codes.count > 3 && codes[3] == 33 ? "MissingAuthenticationTokenException" : "UnrecognizedClientException"
        }
        if codes.starts(with: [4, 23, 24]) { return "ResourceNotFoundException" }
        if codes.starts(with: [4, 23, 35]) { return "ResourceInUseException" }
        if codes == [3, 37, 54] { return "InternalServerError" }
        if codes.count >= 2, codes[0] == 4, codes[1] == 37 {
            if codes.count >= 5, codes[3] == 39, let code = Self.dynamoDBCodes[codes[4]] { return code }
            if codes.count >= 4, codes[3] == 42 { return "AccessDeniedException" }
            if codes.count >= 4, codes[3] == 44 { return "ValidationException" }
        }
        switch errorClass {
        case 1, 2: return "InternalServerError"
        case 3: return "InternalFailure"
        default: return "DAXError"
        }
    }

    /// The fifth code of a `[4, 37, 38, 39, n]` sequence and the DynamoDB exception it stands for.
    static let dynamoDBCodes: [Int: String] = [
        40: "ProvisionedThroughputExceededException",
        41: "ResourceNotFoundException",
        43: "ConditionalCheckFailedException",
        45: "ResourceInUseException",
        46: "ValidationException",
        47: "InternalServerError",
        48: "ItemCollectionSizeLimitExceededException",
        49: "LimitExceededException",
        50: "ThrottlingException",
        57: "TransactionConflictException",
        58: "TransactionCanceledException",
        59: "TransactionInProgressException",
        60: "IdempotentParameterMismatchException",
        61: "RequestLimitExceeded",
    ]

    /// The HTTP status: the one the node gave, else 400 for the request's own errors and 500 for the rest.
    var httpStatus: Int {
        if let status { return status }
        return errorClass == 4 ? 400 : 500
    }

    /// The error as a connection's other errors are, with the cancellation reasons' items already read.
    func dynamoDBError(operation: String, region: String?, reasons: [DynamoDBCancellationReason] = []) -> DynamoDBError {
        var text = message
        if codes.count >= 4, codes[0] == 4, codes[1] == 37, codes[3] == 44, text.isEmpty { text = "NotImplementedException" }
        return DynamoDBError(code: exceptionCode, message: text, status: httpStatus, requestID: requestID, service: .daxManagement, operation: operation,
                             region: region, cancellationReasons: reasons)
    }
}

/// A reply PuggleDB couldn't read, or a connection that ended, while talking to a DAX node.
struct DAXTransportError: Error, Hashable, Sendable {
    enum Kind: Hashable, Sendable {
        /// Nothing was sent: the connection couldn't be opened or the first byte couldn't go. Any request may be sent
        /// again.
        case notSent
        /// The connection ended or timed out after the request went: a write may or may not have been made.
        case lost
        /// The reply isn't what DAX sends.
        case unreadable
    }

    var kind: Kind
    /// A sentence: "dax-node.example.com:8111 closed the connection."
    var description: String
    /// The node, for messages.
    var place: String

    func dynamoDBError(operation: String, region: String?) -> DynamoDBError {
        switch kind {
        case .notSent, .lost:
            .unreachable(description, host: place, isTransient: kind == .lost, service: .daxManagement, operation: operation, region: region)
        case .unreadable:
            .unreadableReply(service: .daxManagement, operation: operation, region: region, status: 0, detail: description)
        }
    }
}
