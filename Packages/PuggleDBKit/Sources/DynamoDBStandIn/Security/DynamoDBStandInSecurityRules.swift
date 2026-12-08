import Foundation

extension DynamoDBStandInRules {
    /// The developer guide's page on tags.
    package static let taggingPage = "https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/Tagging.html"
    /// TagResource's API page.
    package static let tagResourcePage = "https://docs.aws.amazon.com/amazondynamodb/latest/APIReference/API_TagResource.html"
    /// ListTagsOfResource's API page.
    package static let listTagsPage = "https://docs.aws.amazon.com/amazondynamodb/latest/APIReference/API_ListTagsOfResource.html"
    /// Encryption at rest.
    package static let encryptionPage = "https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/encryption.howitworks.html"
    /// SSESpecification's API page.
    package static let sseSpecificationPage = "https://docs.aws.amazon.com/amazondynamodb/latest/APIReference/API_SSESpecification.html"
    /// Table classes.
    package static let tableClassesPage = "https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/HowItWorks.TableClasses.html"
    /// Warm throughput.
    package static let warmThroughputPage = "https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/warm-throughput.html"
    /// AWS KMS's ListAliases page.
    package static let kmsListAliasesPage = "https://docs.aws.amazon.com/kms/latest/APIReference/API_ListAliases.html"
    /// AWS KMS's DescribeKey page.
    package static let kmsDescribeKeyPage = "https://docs.aws.amazon.com/kms/latest/APIReference/API_DescribeKey.html"

    /// Resource-based policies.
    package static let resourcePolicyPage = "https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/access-control-resource-based.html"
    /// PutResourcePolicy's API page.
    package static let putResourcePolicyPage = "https://docs.aws.amazon.com/amazondynamodb/latest/APIReference/API_PutResourcePolicy.html"
    /// GetResourcePolicy's API page.
    package static let getResourcePolicyPage = "https://docs.aws.amazon.com/amazondynamodb/latest/APIReference/API_GetResourcePolicy.html"
    /// DeleteResourcePolicy's API page.
    package static let deleteResourcePolicyPage = "https://docs.aws.amazon.com/amazondynamodb/latest/APIReference/API_DeleteResourcePolicy.html"
    /// Cross-account access with resource-based policies.
    package static let crossAccountPage = "https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/rbac-cross-account-access.html"
    /// Block public access for resource-based policies.
    package static let blockPublicAccessPage = "https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/rbac-bpa-rbp.html"
    /// Resource-based policy considerations.
    package static let policyConsiderationsPage = "https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/rbac-considerations.html"

    /// Tags, encryption, table classes, warm throughput, AWS KMS and resource-based policies.
    package static let securityRules: [DynamoDBStandInRule] = [
        tagsKept, tagsArnMissing, tagsMissing, tagKeysMissing, tagsInvalidArn, tagsNotFound, tagInvalid, tagReservedPrefix, tagLimit, tagsBadToken,
        settingsShown, sseTypeInvalid, sseKeyWithoutEncryption, sseKeyNotFound, sseKeyDisabled, tableClassInvalid, warmInvalid, warmDecrease, kmsKeys,
        policiesKept, policyDecisions, policyCrossAccount, policyArnMissing, policyMissing, policyInvalidArn, policyResourceNotFound, policyNotFound,
        policyRevisionMismatch, policyBusy, policyTooLarge, policyInvalid, policyResourceMismatch, policyPublic, policySelfLockout, policyExplicitDeny,
        policyManagedKey,
    ]

    // MARK: Tags

    package static let tagsKept = DynamoDBStandInRule(
        "tags.kept", sources: [taggingPage, tagResourcePage, listTagsPage],
        summary: "TagResource, UntagResource and ListTagsOfResource keep a table's tags, at once rather than eventually; a key set again takes the "
            + "new value; CreateTable's Tags are kept the same way; ListTagsOfResource gives 10 a page with a NextToken; deleting the table "
            + "forgets them, so a table made again under its name, or restored, has none.", runSheet: "q11")

    package static let tagsArnMissing = DynamoDBStandInRule(
        "tags.arn-missing", sources: [tagResourcePage], summary: "A tag request without ResourceArn is refused.", code: "ValidationException",
        namespace: validateNamespace,
        message: "1 validation error detected: Value null at 'resourceArn' failed to satisfy constraint: Member must not be null", runSheet: "q4")

    package static let tagsMissing = DynamoDBStandInRule(
        "tags.tags-missing", sources: [tagResourcePage], summary: "TagResource without Tags is refused.", code: "ValidationException",
        namespace: validateNamespace, message: "1 validation error detected: Value null at 'tags' failed to satisfy constraint: Member must not be null",
        runSheet: "q4")

    package static let tagKeysMissing = DynamoDBStandInRule(
        "tags.keys-missing", sources: ["https://docs.aws.amazon.com/amazondynamodb/latest/APIReference/API_UntagResource.html"],
        summary: "UntagResource without TagKeys is refused.", code: "ValidationException", namespace: validateNamespace,
        message: "1 validation error detected: Value null at 'tagKeys' failed to satisfy constraint: Member must not be null", runSheet: "q4")

    package static let tagsInvalidArn = DynamoDBStandInRule(
        "tags.invalid-arn", sources: [tagResourcePage], summary: "A ResourceArn that isn't a table's ARN is refused.", code: "ValidationException",
        message: "Invalid TableArn: Invalid ResourceArn provided as input {arn}", runSheet: "q11")

    package static let tagsNotFound = DynamoDBStandInRule(
        "tags.not-found", sources: [tagResourcePage], summary: "A ResourceArn naming a table the account doesn't have is refused as not found.",
        code: "ResourceNotFoundException", message: "Requested resource not found: ResourcArn: {arn} not found", runSheet: "q11")

    package static let tagInvalid = DynamoDBStandInRule(
        "tags.invalid", sources: [taggingPage],
        summary: "A tag whose key isn't 1 to 128 characters, whose value is over 256, or that has a character other than letters, digits, "
            + "white space and + - = . _ : / is refused.", code: "ValidationException",
        message: "One or more parameter values were invalid: {reason}", runSheet: "q11")

    package static let tagReservedPrefix = DynamoDBStandInRule(
        "tags.reserved-prefix", sources: [taggingPage], summary: "A tag key starting with aws: is refused: AWS assigns those.",
        code: "ValidationException", message: "One or more parameter values were invalid: Tag keys starting with aws: are reserved for AWS",
        runSheet: "q11")

    package static let tagLimit = DynamoDBStandInRule(
        "tags.limit", sources: [taggingPage],
        summary: "Tags that would leave a table with more than 50, or more than 10 KB of keys and values, are refused, and none are set.",
        code: "LimitExceededException", message: "A table can have at most 50 tags, of at most 10 KB in all", runSheet: "q11")

    package static let tagsBadToken = DynamoDBStandInRule(
        "tags.bad-token", sources: [listTagsPage], summary: "A NextToken ListTagsOfResource didn't give is refused.", code: "ValidationException",
        message: "Invalid NextToken", runSheet: "q11")

    // MARK: Encryption, table class, warm throughput

    package static let settingsShown = DynamoDBStandInRule(
        "settings.shown", sources: [encryptionPage, tableClassesPage, warmThroughputPage],
        summary: "A table's description shows SSEDescription (Status, SSEType KMS, KMSMasterKeyArn) when it's encrypted with a KMS key and none "
            + "for the AWS owned key; TableClassSummary, with LastUpdateDateTime once the class changed; and WarmThroughput for the table and "
            + "each global secondary index: 12,000 reads and 4,000 writes a second unless more was asked for, or the provisioned capacity when "
            + "that's higher. Changing encryption, class or warm throughput makes the table UPDATING for --update-seconds.", runSheet: "q9")

    package static let sseTypeInvalid = DynamoDBStandInRule(
        "settings.sse-type", sources: [sseSpecificationPage], summary: "An SSEType other than KMS is refused.", code: "ValidationException",
        message: "One or more parameter values were invalid: Unsupported SSEType: {type}", runSheet: "q9")

    package static let sseKeyWithoutEncryption = DynamoDBStandInRule(
        "settings.sse-key-disabled-encryption", sources: [sseSpecificationPage],
        summary: "A KMSMasterKeyId with Enabled false is refused.", code: "ValidationException",
        message: "One or more parameter values were invalid: KMSMasterKeyId can only be specified when SSE is enabled", runSheet: "q9")

    package static let sseKeyNotFound = DynamoDBStandInRule(
        "settings.sse-key-not-found", sources: [sseSpecificationPage, kmsDescribeKeyPage],
        summary: "A KMSMasterKeyId that names no key of the account's in the region is refused.", code: "ValidationException",
        message: "One or more parameter values were invalid: KMS key {key} was not found", runSheet: "q9")

    package static let sseKeyDisabled = DynamoDBStandInRule(
        "settings.sse-key-disabled", sources: [sseSpecificationPage, encryptionPage],
        summary: "A KMS key that's disabled is refused.", code: "ValidationException",
        message: "One or more parameter values were invalid: KMS key {key} is disabled", runSheet: "q9")

    package static let tableClassInvalid = DynamoDBStandInRule(
        "settings.table-class", sources: [tableClassesPage], summary: "A TableClass other than STANDARD or STANDARD_INFREQUENT_ACCESS is refused.",
        code: "ValidationException", namespace: validateNamespace,
        message: "1 validation error detected: Value '{value}' at 'tableClass' failed to satisfy constraint: Member must satisfy enum value set: "
            + "[STANDARD_INFREQUENT_ACCESS, STANDARD]", runSheet: "q4")

    package static let warmInvalid = DynamoDBStandInRule(
        "settings.warm-invalid", sources: [warmThroughputPage],
        summary: "WarmThroughput without ReadUnitsPerSecond or WriteUnitsPerSecond, or with one below 1, is refused.", code: "ValidationException",
        message: "One or more parameter values were invalid: {member} must be at least 1", runSheet: "q9")

    package static let warmDecrease = DynamoDBStandInRule(
        "settings.warm-decrease", sources: [warmThroughputPage],
        summary: "Warm throughput can only go up: an UpdateTable asking for less than the table has is refused.", code: "ValidationException",
        message: "One or more parameter values were invalid: Warm throughput can't be decreased", runSheet: "q9")

    // MARK: AWS KMS

    package static let kmsKeys = DynamoDBStandInRule(
        "kms.keys", sources: [kmsListAliasesPage, kmsDescribeKeyPage],
        summary: "AWS KMS answers ListKeys, ListAliases and DescribeKey for each account and region: alias/puggledb-test (enabled) and "
            + "alias/puggledb-disabled (disabled), customer managed keys, and alias/aws/dynamodb, listed without a TargetKeyId until DynamoDB's "
            + "AWS managed key is made, when a table is encrypted with it or DescribeKey names it.", isDocumentedText: true)

    // MARK: Resource-based policies

    package static let policiesKept = DynamoDBStandInRule(
        "policies.kept", sources: [resourcePolicyPage, putResourcePolicyPage, getResourcePolicyPage, deleteResourcePolicyPage, policyConsiderationsPage],
        summary: "PutResourcePolicy, GetResourcePolicy and DeleteResourcePolicy keep a table's or an existing stream's policy, applied at once "
            + "rather than eventually. The revision ID is the time of the change in milliseconds since 1970, as in the API's example; the same "
            + "document again gives the same one; ExpectedRevisionId NO_POLICY puts only when there's none. DeleteResourcePolicy without a "
            + "policy answers without a RevisionId. CreateTable's ResourcePolicy is kept the same way. A changed policy can't be changed again "
            + "for 15 seconds (the control endpoint's settle ends that sooner). Deleting a table forgets its policy and its streams'.",
        runSheet: "q12")

    package static let policyDecisions = DynamoDBStandInRule(
        "policies.decisions", sources: [resourcePolicyPage, "https://docs.aws.amazon.com/IAM/latest/UserGuide/reference_policies_evaluation-logic.html"],
        summary: "A request is checked against the policy of each table or stream it names: a statement applies when its Principal names the "
            + "caller (everyone, its account, its account's root, its ARN, or a role session's role), its Action the operation (wildcards, any "
            + "case) and its Resource the table, the index queried or the stream (wildcards); an explicit Deny wins. Statements with a "
            + "Condition, NotPrincipal, NotAction or NotResource take no part, and PartiQL statements and the stand-in's own operations aren't "
            + "checked against policies, except the policy operations themselves.", runSheet: "q12")

    package static let policyCrossAccount = DynamoDBStandInRule(
        "policies.cross-account", sources: [crossAccountPage],
        summary: "A request naming another account's table, index or stream by its ARN reaches that account's when its policy allows the "
            + "caller the operation, and counts against the owner's table (capacity, metrics, events); one that names tables of more than one "
            + "account is refused as a gap.", isDocumentedText: true)

    package static let policyArnMissing = DynamoDBStandInRule(
        "policies.arn-missing", sources: [putResourcePolicyPage], summary: "A policy request without ResourceArn is refused.",
        code: "ValidationException", namespace: validateNamespace,
        message: "1 validation error detected: Value null at 'resourceArn' failed to satisfy constraint: Member must not be null", runSheet: "q4")

    package static let policyMissing = DynamoDBStandInRule(
        "policies.policy-missing", sources: [putResourcePolicyPage], summary: "PutResourcePolicy without Policy is refused.",
        code: "ValidationException", namespace: validateNamespace,
        message: "1 validation error detected: Value null at 'policy' failed to satisfy constraint: Member must not be null", runSheet: "q4")

    package static let policyInvalidArn = DynamoDBStandInRule(
        "policies.invalid-arn", sources: [putResourcePolicyPage], summary: "A ResourceArn that isn't a table's or a stream's ARN is refused.",
        code: "ValidationException", message: "Invalid ResourceArn provided as input {arn}", runSheet: "q12")

    package static let policyResourceNotFound = DynamoDBStandInRule(
        "policies.resource-not-found", sources: [putResourcePolicyPage, policyConsiderationsPage],
        summary: "A ResourceArn naming a table or stream the account doesn't have is refused as not found.",
        code: "ResourceNotFoundException", message: "Requested resource not found: {arn}", runSheet: "q12")

    package static let policyNotFound = DynamoDBStandInRule(
        "policies.not-found", sources: [getResourcePolicyPage, deleteResourcePolicyPage],
        summary: "GetResourcePolicy of a resource without a policy, or DeleteResourcePolicy with an ExpectedRevisionId when there's none, is "
            + "refused with PolicyNotFoundException.", code: "PolicyNotFoundException",
        message: "Resource-based policy not found for the provided ResourceArn: {arn}", runSheet: "q12")

    package static let policyRevisionMismatch = DynamoDBStandInRule(
        "policies.revision-mismatch", sources: [putResourcePolicyPage, deleteResourcePolicyPage],
        summary: "An ExpectedRevisionId that isn't the policy's (or NO_POLICY when there is one) is refused with PolicyNotFoundException.",
        code: "PolicyNotFoundException",
        message: "Resource-based policy not found for the provided ResourceArn and ExpectedRevisionId: {arn}", runSheet: "q12")

    package static let policyBusy = DynamoDBStandInRule(
        "policies.busy", sources: [policyConsiderationsPage],
        summary: "A changed policy put within 15 seconds of its last change is refused as in use.", code: "ResourceInUseException",
        message: "Attempt to change a resource which is still in use: A resource-based policy update is in progress for {arn}", runSheet: "q12")

    package static let policyTooLarge = DynamoDBStandInRule(
        "policies.too-large", sources: [putResourcePolicyPage, policyConsiderationsPage],
        summary: "A policy of more than 20 KB, white space counted, is refused.", code: "ValidationException",
        message: "Policy size {size} bytes exceeds the maximum of 20480 bytes", runSheet: "q12")

    package static let policyInvalid = DynamoDBStandInRule(
        "policies.invalid", sources: [putResourcePolicyPage, "https://docs.aws.amazon.com/IAM/latest/UserGuide/reference_policies_grammar.html"],
        summary: "A policy that isn't a JSON object of statements, each with an Effect of Allow or Deny, a principal, an action and a resource, "
            + "with DynamoDB's actions only, is refused.", code: "ValidationException", message: "Invalid policy document: {reason}", runSheet: "q12")

    package static let policyResourceMismatch = DynamoDBStandInRule(
        "policies.resource-mismatch", sources: [putResourcePolicyPage],
        summary: "A statement whose Resource names something besides the table (or its indexes) or the stream the policy is put on is refused.",
        code: "ValidationException", message: "Policy document contains a resource {resource} that doesn't match the resource {arn}", runSheet: "q12")

    package static let policyPublic = DynamoDBStandInRule(
        "policies.public", sources: [blockPublicAccessPage],
        summary: "An Allow statement for every principal (*) without a trusted condition key (aws:PrincipalAccount, aws:PrincipalArn, "
            + "aws:SourceVpc and the rest), whose values have no wildcards or variables, is refused, as block public access does.",
        code: "AccessDeniedException",
        message: "Block public access: the policy grants public access to the resource, so it can't be put", runSheet: "q12")

    package static let policySelfLockout = DynamoDBStandInRule(
        "policies.self-lockout", sources: [putResourcePolicyPage],
        summary: "A policy that denies the caller PutResourcePolicy is refused unless ConfirmRemoveSelfResourceAccess is true.",
        code: "ValidationException",
        message: "The policy would remove {caller}'s permission to change it; set ConfirmRemoveSelfResourceAccess to true to put it anyway",
        runSheet: "q12")

    package static let policyExplicitDeny = DynamoDBStandInRule(
        "policies.explicit-deny", sources: [resourcePolicyPage, "https://docs.aws.amazon.com/IAM/latest/UserGuide/troubleshoot_access-denied.html"],
        summary: "A request a resource-based policy explicitly denies the caller is refused.", code: "AccessDeniedException",
        message: "User: {caller} is not authorized to perform: dynamodb:{operation} on resource: {resource} with an explicit deny in a "
            + "resource-based policy", runSheet: "q12")

    package static let policyManagedKey = DynamoDBStandInRule(
        "policies.managed-key", sources: [policyConsiderationsPage],
        summary: "Another account's table encrypted with DynamoDB's AWS managed key is refused, even when its policy allows the caller.",
        code: "AccessDeniedException",
        message: "User: {caller} is not authorized to perform: dynamodb:{operation} on resource: {resource} because the table is encrypted with "
            + "an AWS managed key", runSheet: "q12")

    /// What the gap's sentence calls a request naming tables of more than one account.
    package static let policyMixedAccounts = "requests that name tables of more than one account"
}
