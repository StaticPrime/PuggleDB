import Foundation

/// An error the stand-in sends in DynamoDB's shape: `{"__type":"<namespace>#<code>","message":"…"}` with its HTTP
/// status, plus any members the error carries (`CancellationReasons`, `ThrottlingReasons`, `Item`).
package struct DynamoDBStandInError: Error, Sendable, Hashable {
    package var code: String
    /// The words; nil leaves `message` out.
    package var message: String?
    package var status: Int
    /// What comes before `#` in `__type`: `com.amazonaws.dynamodb.v20120810`, `com.amazon.coral.service`,
    /// `com.amazon.coral.validate`.
    package var namespace: String
    /// Members besides `__type` and `message`.
    package var members: [String: DynamoDBStandInJSON]
    /// The rule that made it, for events and tests; nil for errors passed on from DynamoDB local.
    package var rule: String?

    package init(code: String, message: String?, status: Int = 400, namespace: String = DynamoDBStandInRules.dynamoDBNamespace,
                 members: [String: DynamoDBStandInJSON] = [:], rule: String? = nil) {
        self.code = code
        self.message = message
        self.status = status
        self.namespace = namespace
        self.members = members
        self.rule = rule
    }

    /// The body: `__type`, `message` and the other members, as JSON.
    package var body: Data {
        var object = members
        object["__type"] = .string(namespace + "#" + code)
        if let message { object["message"] = .string(message) }
        return DynamoDBStandInJSON.object(object).data
    }
}

/// One behavior of DynamoDB's that the stand-in plays where DynamoDB local doesn't, with the AWS documentation page it
/// follows and, for an error, DynamoDB's code, namespace, status and words. The front takes every text it makes from
/// here, so a live round against AWS corrects this table and nothing else.
package struct DynamoDBStandInRule: Sendable, Hashable {
    /// The rule's ID in events and tests: "auth.missing-token".
    package let id: String
    /// The AWS pages it follows, in full.
    package let sources: [String]
    /// What the stand-in does, in a sentence.
    package let summary: String
    /// For an error: the code, its namespace and status, and the words with `{name}` placeholders.
    package let code: String?
    package let namespace: String
    package let status: Int
    package let message: String?
    /// Whether `message` (and the code's namespace and status) is the AWS page's own. When false it's DynamoDB local's
    /// wording or the stand-in's own, for the live round to confirm.
    package let isDocumentedText: Bool
    /// The live round's question that confirms it (research/dynamodb-standin.md §10, "q2"); nil when it's documented.
    package let runSheet: String?

    package init(_ id: String, sources: [String], summary: String, code: String? = nil, namespace: String = DynamoDBStandInRules.dynamoDBNamespace,
                 status: Int = 400, message: String? = nil, isDocumentedText: Bool = false, runSheet: String? = nil) {
        self.id = id
        self.sources = sources
        self.summary = summary
        self.code = code
        self.namespace = namespace
        self.status = status
        self.message = message
        self.isDocumentedText = isDocumentedText
        self.runSheet = runSheet
    }

    /// `message` with each `{name}` replaced by its value.
    package func message(_ values: [String: String] = [:]) -> String {
        var text = message ?? ""
        for (name, value) in values {
            text = text.replacingOccurrences(of: "{\(name)}", with: value)
        }
        return text
    }

    /// The error this rule sends, its words filled in from `values`.
    package func error(_ values: [String: String] = [:], members: [String: DynamoDBStandInJSON] = [:]) -> DynamoDBStandInError {
        DynamoDBStandInError(code: code ?? "UnknownOperationException", message: message == nil ? nil : message(values), status: status,
                             namespace: namespace, members: members, rule: id)
    }
}

/// The stand-in's rule table: every error and fixed behavior of the front, then each rule area's.
///
/// Rule areas add one term to `table` (`+ protectionRules`), with their rules as `static let`s in an extension in
/// their own files. Pages are cited in full; `isDocumentedText` is true only when the page has the words.
package enum DynamoDBStandInRules {
    /// DynamoDB's own errors: `com.amazonaws.dynamodb.v20120810#ResourceNotFoundException` [errors].
    package static let dynamoDBNamespace = "com.amazonaws.dynamodb.v20120810"
    /// The errors AWS's front door sends before DynamoDB sees a request (signatures, keys, unknown operations).
    package static let serviceNamespace = "com.amazon.coral.service"
    /// Validation errors: `com.amazon.coral.validate#ValidationException`.
    package static let validateNamespace = "com.amazon.coral.validate"

    /// The developer guide's page of DynamoDB's errors and their words.
    package static let errorsPage = "https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/Programming.Errors.html"
    /// The low-level API page: the wire, the headers, `x-amz-crc32`.
    package static let lowLevelPage = "https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/Programming.LowLevelAPI.html"
    /// AWS's errors common to every service.
    package static let commonErrorsPage = "https://docs.aws.amazon.com/amazondynamodb/latest/APIReference/CommonErrors.html"
    /// IAM's page on Signature Version 4.
    package static let signaturePage = "https://docs.aws.amazon.com/IAM/latest/UserGuide/reference_sigv.html"
    /// DynamoDB local's usage notes.
    package static let localUsagePage = "https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/DynamoDBLocal.UsageNotes.html"

    /// Every rule, by area.
    package static let table: [DynamoDBStandInRule] = frontRules
        + statusRules
        + endpointRules
        + protectionRules
        + replicationRules
        + identityRules
        + faultRules
        + securityRules

    /// A rule by its ID.
    package static let byID: [String: DynamoDBStandInRule] = Dictionary(table.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

    /// The stand-in's own sentence for what AWS does and it can't play.
    package static func gapSentence(_ what: String) -> String {
        "The local DynamoDB stand-in doesn't support \(what)."
    }

    /// The stand-in's refusal of something AWS does and it can't play: UnknownOperationException with "The local
    /// DynamoDB stand-in doesn't support <what>.", as DynamoDB local refuses an operation it lacks.
    package static func gap(_ what: String) -> DynamoDBStandInError {
        gapRule.error(["what": what])
    }

    // MARK: The front's rules

    /// The front's rules: signatures, the request's shape, routing and pass-through.
    package static let frontRules: [DynamoDBStandInRule] = [
        missingAuthentication, incompleteSignature, unrecognizedClient, expiredToken, invalidSignature, signatureExpired, serialization,
        unknownOperation, missingTarget, notPost, gapRule, serviceGap, otherAccountResource, otherRegionResource, localUnreachable, internalError, health,
        crc32, requestID, localFailure, statementMissing, sequenceNumberUnknown, ttlStreamRecord,
    ]

    /// A request without `Authorization`.
    package static let missingAuthentication = DynamoDBStandInRule(
        "auth.missing-token", sources: [errorsPage],
        summary: "A request without an Authorization header is refused before it reaches DynamoDB local, which would refuse it in its own words.",
        code: "MissingAuthenticationTokenException", namespace: serviceNamespace,
        message: "Request must contain a valid (registered) AWS Access Key ID.", isDocumentedText: true, runSheet: "q2")

    /// An `Authorization` header that isn't a whole Signature Version 4 one.
    package static let incompleteSignature = DynamoDBStandInRule(
        "auth.incomplete-signature", sources: [errorsPage, signaturePage],
        summary: "An Authorization header without the algorithm, the credential scope, the signed headers or the signature, or a request "
            + "without X-Amz-Date, is refused; the words name what's missing, as AWS's JSON services do.",
        code: "IncompleteSignatureException", namespace: serviceNamespace, runSheet: "q2")

    /// An access key nobody issued, or a session token that isn't its key's.
    package static let unrecognizedClient = DynamoDBStandInRule(
        "auth.unrecognized-client", sources: [errorsPage],
        summary: "A request signed with an access key the stand-in didn't issue, or with a session token that isn't the key's, is refused; "
            + "the page's words are \"The Access Key ID or security token is invalid.\", and the stand-in sends the words AWS's JSON services send.",
        code: "UnrecognizedClientException", namespace: serviceNamespace, message: "The security token included in the request is invalid.",
        runSheet: "q2")

    /// A temporary key past its expiry.
    package static let expiredToken = DynamoDBStandInRule(
        "auth.expired-token", sources: [commonErrorsPage],
        summary: "A request signed with temporary keys that have expired is refused.",
        code: "ExpiredTokenException", namespace: serviceNamespace, message: "The security token included in the request is expired", runSheet: "q2")

    /// A signature that doesn't match the request.
    package static let invalidSignature = DynamoDBStandInRule(
        "auth.invalid-signature", sources: [signaturePage],
        summary: "A signature that matches the request for none of the endpoint's host names is refused.",
        code: "InvalidSignatureException", namespace: serviceNamespace,
        message: "The request signature we calculated does not match the signature you provided. Check your AWS Secret Access Key and signing "
            + "method. Consult the service documentation for details.", runSheet: "q2")

    /// A request whose date is too far from the clock.
    package static let signatureExpired = DynamoDBStandInRule(
        "auth.signature-expired", sources: [signaturePage],
        summary: "A request dated more than the window (15 minutes unless --signature-window says) before or after the stand-in's clock is "
            + "refused; IAM's page says a signed request must reach AWS within 5 minutes of its date.",
        code: "InvalidSignatureException", namespace: serviceNamespace, runSheet: "q3")

    /// A body that isn't a JSON object.
    package static let serialization = DynamoDBStandInRule(
        "request.serialization", sources: [lowLevelPage],
        summary: "A body that isn't a JSON object is refused with 400, where DynamoDB local answers 500 InternalFailure.",
        code: "SerializationException", namespace: serviceNamespace, message: "The request body isn't a JSON object.", runSheet: "q4")

    /// An operation DynamoDB doesn't have.
    package static let unknownOperation = DynamoDBStandInRule(
        "request.unknown-operation", sources: [commonErrorsPage],
        summary: "An X-Amz-Target the service doesn't have is refused in DynamoDB local's words.",
        code: "UnknownOperationException", message: "An unknown operation was requested.", runSheet: "q4")

    /// A signed request without `X-Amz-Target`.
    package static let missingTarget = DynamoDBStandInRule(
        "request.missing-target", sources: [lowLevelPage],
        summary: "A signed request without X-Amz-Target is refused with 400, where DynamoDB local answers 500 InternalFailure.",
        code: "UnknownOperationException", message: "An unknown operation was requested.", runSheet: "q4")

    /// A request that isn't a POST.
    package static let notPost = DynamoDBStandInRule(
        "request.not-post", sources: [lowLevelPage],
        summary: "DynamoDB's operations are POSTs to /; any other method is refused with 400, where DynamoDB local answers 500 InternalFailure.",
        code: "UnknownOperationException", message: "An unknown operation was requested.", runSheet: "q4")

    /// What AWS does and the stand-in can't play.
    package static let gapRule = DynamoDBStandInRule(
        "standin.gap", sources: [localUsagePage],
        summary: "An operation DynamoDB has and the stand-in doesn't play is refused in the stand-in's own words, as DynamoDB local refuses "
            + "an operation it lacks.",
        code: "UnknownOperationException", message: "The local DynamoDB stand-in doesn't support {what}.")

    /// A service the stand-in doesn't answer yet.
    package static let serviceGap = DynamoDBStandInRule(
        "standin.service-gap", sources: [commonErrorsPage],
        summary: "A request signed for a service the stand-in doesn't answer is refused in the stand-in's own words.",
        code: "UnknownOperationException", namespace: serviceNamespace, message: "The local DynamoDB stand-in doesn't answer {service}.")

    /// A table, stream or index ARN of another account.
    package static let otherAccountResource = DynamoDBStandInRule(
        "request.other-account", sources: ["https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/access-control-resource-based.html"],
        summary: "A table or stream named by the ARN of another account is refused unless that account's resource-based policy allows the "
            + "caller (the security area's hook decides); DynamoDB local would use the caller's own table of that name.",
        code: "AccessDeniedException",
        message: "User: {caller} is not authorized to perform: dynamodb:{operation} on resource: {resource} because no resource-based policy allows "
            + "the dynamodb:{operation} action", runSheet: "q12")

    /// A table or stream ARN of another region.
    package static let otherRegionResource = DynamoDBStandInRule(
        "request.other-region", sources: [errorsPage],
        summary: "A table or stream named by the ARN of another region than the request's is refused as not found; DynamoDB local would use "
            + "the caller's own table of that name.",
        code: "ResourceNotFoundException", message: "Requested resource not found: {resource}", runSheet: "q12")

    /// DynamoDB local didn't answer.
    package static let localUnreachable = DynamoDBStandInRule(
        "standin.local-unreachable", sources: [errorsPage],
        summary: "When DynamoDB local doesn't answer, the request gets DynamoDB's 500 InternalServerError with the stand-in's reason.",
        code: "InternalServerError", status: 500, message: "The local DynamoDB stand-in couldn't reach DynamoDB local: {reason}")

    /// An owned operation failed in a way it didn't mean to answer.
    package static let internalError = DynamoDBStandInRule(
        "standin.internal-error", sources: [errorsPage],
        summary: "When an operation the stand-in plays fails unexpectedly, the request gets DynamoDB's 500 InternalServerError with the reason.",
        code: "InternalServerError", status: 500, message: "The local DynamoDB stand-in failed: {reason}")

    /// `GET /` without a signature.
    package static let health = DynamoDBStandInRule(
        "request.health", sources: [lowLevelPage],
        summary: "An unsigned GET of / answers 200 \"healthy: <host>\" as plain text, the way DynamoDB's endpoints answer a browser; "
            + "a live run needs nothing more to know the front is up.", message: "healthy: {host} ", runSheet: "q4")

    /// `x-amz-crc32` on every reply.
    package static let crc32 = DynamoDBStandInRule(
        "reply.crc32", sources: [lowLevelPage],
        summary: "Every reply carries x-amz-crc32, the decimal CRC-32 of its body as sent, worked out again after every rewrite; DynamoDB "
            + "local sends it on 200 replies only, and whether AWS sends it on errors is for the live round.", runSheet: "q6")

    /// `x-amzn-RequestId` in AWS's form.
    package static let requestID = DynamoDBStandInRule(
        "reply.request-id", sources: [errorsPage],
        summary: "Every reply carries a new x-amzn-RequestId of 52 upper-case letters and digits, as the page's example has it, where "
            + "DynamoDB local sends a UUID.", runSheet: "q6")

    /// ExecuteStatement's page.
    package static let executeStatementPage = "https://docs.aws.amazon.com/amazondynamodb/latest/APIReference/API_ExecuteStatement.html"
    /// GetShardIterator's page.
    package static let getShardIteratorPage = "https://docs.aws.amazon.com/amazondynamodb/latest/APIReference/API_streams_GetShardIterator.html"
    /// Time to Live's deletes in DynamoDB Streams.
    package static let ttlStreamsPage = "https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/time-to-live-ttl-streams.html"

    /// What the gap for two tables whose names differ only in case calls them.
    package static let caseOnlyNames = "two tables whose names differ only in case"
    /// The `userIdentity` of a stream record of an item Time to Live deleted, as the page shows it.
    package static let ttlUserIdentity = #"{"principalId":"dynamodb.amazonaws.com","type":"Service"}"#

    /// DynamoDB local's own failures.
    package static let localFailure = DynamoDBStandInRule(
        "local.failure", sources: [errorsPage],
        summary: "DynamoDB local's 500 InternalFailure, for what it can't handle (a table whose name differs only in case from another's, a "
            + "request it can't read), is answered as DynamoDB's InternalServerError, and the event localFailure keeps DynamoDB local's words.",
        code: "InternalServerError", status: 500, message: "Internal server error", runSheet: "q1")

    /// ExecuteStatement without `Statement`.
    package static let statementMissing = DynamoDBStandInRule(
        "local.statement-missing", sources: [executeStatementPage],
        summary: "ExecuteStatement without a Statement, which DynamoDB local fails with a 500, is refused as DynamoDB refuses a missing required "
            + "member, in DynamoDB local's words for the other ones.",
        code: "ValidationException", namespace: validateNamespace, message: "Value null at 'statement' failed to satisfy constraint: Member must not be null",
        runSheet: "q4")

    /// GetShardIterator at a sequence number the shard doesn't have.
    package static let sequenceNumberUnknown = DynamoDBStandInRule(
        "local.sequence-number", sources: [getShardIteratorPage],
        summary: "GetShardIterator at a sequence number that isn't the shard's, which DynamoDB local fails with a 500 for AT_SEQUENCE_NUMBER, is "
            + "refused as DynamoDB local refuses it for AFTER_SEQUENCE_NUMBER.",
        code: "ValidationException", namespace: validateNamespace, message: "Invalid SequenceNumber for the shard", runSheet: "q1")

    /// Stream records of Time to Live's deletes.
    package static let ttlStreamRecord = DynamoDBStandInRule(
        "streams.ttl-record", sources: [ttlStreamsPage],
        summary: "A stream record of an item Time to Live deleted is a REMOVE whose userIdentity is the service dynamodb.amazonaws.com, as the "
            + "page shows it; DynamoDB local writes UNKNOWN_TO_SDK_VERSION without a userIdentity.", isDocumentedText: true)
}
