@testable import DynamoDBStandIn
import Foundation
@testable import PuggleDBKit
import Testing

/// Resource-based policies, against a fake DynamoDB local that keeps tables: what's kept, what's refused, and what a
/// policy lets another account do.
@Suite("DynamoDB stand-in resource-based policies")
struct DynamoDBStandInResourcePolicyTests {
    typealias Support = DynamoDBStandInTestSupport
    typealias Policies = DynamoDBStandInResourcePolicies

    static let arn = "arn:aws:dynamodb:us-east-1:123456789012:table/"
    static let extra = DynamoDBStandInConfiguration.Account.extra

    /// A policy of `statements`.
    static func policy(_ statements: [DynamoDBStandInJSON]) -> String {
        DynamoDBStandInJSON.object(["Version": "2012-10-17", "Statement": .array(statements)]).text
    }

    /// A statement letting `principal` do `actions` on `resources`.
    static func statement(_ effect: String = "Allow", principal: DynamoDBStandInJSON = ["AWS": "arn:aws:iam::210987654321:root"],
                          actions: [String], resources: [String], condition: DynamoDBStandInJSON? = nil) -> DynamoDBStandInJSON {
        var statement: [String: DynamoDBStandInJSON] = [
            "Effect": .string(effect), "Principal": principal, "Action": .array(actions.map(DynamoDBStandInJSON.string)),
            "Resource": .array(resources.map(DynamoDBStandInJSON.string)),
        ]
        statement["Condition"] = condition
        return .object(statement)
    }

    static func send(_ standIn: DynamoDBStandIn, _ operation: String, _ body: DynamoDBStandInJSON, keys: AWSCredentials = Support.keys) async throws
        -> Support.Reply {
        try await Support.send(standIn.awsURL, operation, body, credentials: keys)
    }

    static func put(_ standIn: DynamoDBStandIn, _ table: String, _ policy: String, _ extra: [String: DynamoDBStandInJSON] = [:]) async throws
        -> Support.Reply {
        var body: [String: DynamoDBStandInJSON] = ["ResourceArn": .string(arn + table), "Policy": .string(policy)]
        body.merge(extra) { _, new in new }
        return try await send(standIn, "PutResourcePolicy", .object(body))
    }

    static func get(_ standIn: DynamoDBStandIn, _ table: String) async throws -> Support.Reply {
        try await send(standIn, "GetResourcePolicy", ["ResourceArn": .string(arn + table)])
    }

    @Test("PutResourcePolicy, GetResourcePolicy and DeleteResourcePolicy keep a table's policy without DynamoDB local: the revision ID is the change's time in milliseconds, the same document keeps it, NO_POLICY and a wrong ExpectedRevisionId are refused with PolicyNotFoundException, a change within 15 seconds of the last is refused as in use, and deleting answers the revision deleted, or nothing when there's none: catches policies lost, or a policy editor that can't tell revisions apart")
    func policies() async throws {
        try await DynamoDBStandInTableStatusTests.withTables({ _ in }) { standIn, local, clock in
            _ = try await Self.send(standIn, "CreateTable", DynamoDBStandInTableStatusTests.music)
            let none = try await Self.get(standIn, "Music")
            #expect(none.code == "PolicyNotFoundException" && none.message == "Resource-based policy not found for the provided ResourceArn: \(Self.arn)Music")

            let first = Self.policy([Self.statement(actions: ["dynamodb:GetItem"], resources: [Self.arn + "Music"])])
            let put = try await Self.put(standIn, "Music", first, ["ExpectedRevisionId": "NO_POLICY"])
            #expect(put.status == 200 && put.json == ["RevisionId": "1765000000000"], "\(put.text)")
            #expect(try await Self.put(standIn, "Music", first).json == ["RevisionId": "1765000000000"])
            #expect(try await Self.put(standIn, "Music", first, ["ExpectedRevisionId": "NO_POLICY"]).code == "PolicyNotFoundException")

            let second = Self.policy([Self.statement(actions: ["dynamodb:GetItem", "dynamodb:Query"], resources: [Self.arn + "Music", Self.arn + "Music/index/*"])])
            let busy = try await Self.put(standIn, "Music", second)
            #expect(busy.code == "ResourceInUseException" && busy.message == DynamoDBStandInRules.policyBusy.message(["arn": Self.arn + "Music"]))
            clock.withLock { $0 += 16 }
            let wrong = try await Self.put(standIn, "Music", second, ["ExpectedRevisionId": "1"])
            #expect(wrong.code == "PolicyNotFoundException" && wrong.message == DynamoDBStandInRules.policyRevisionMismatch.message(["arn": Self.arn + "Music"]))
            #expect(try await Self.put(standIn, "Music", second, ["ExpectedRevisionId": "1765000000000"]).json == ["RevisionId": "1765000016000"])
            #expect(try await Self.get(standIn, "Music").json == ["Policy": .string(second), "RevisionId": "1765000016000"])
            #expect(try await Self.put(standIn, "Music", first).code == "ResourceInUseException")
            await standIn.front.settle()
            #expect(try await Self.put(standIn, "Music", first).json == ["RevisionId": "1765000016001"])

            let arn = DynamoDBStandInJSON.string(Self.arn + "Music")
            #expect(try await Self.send(standIn, "DeleteResourcePolicy", ["ResourceArn": arn, "ExpectedRevisionId": "1"]).code == "PolicyNotFoundException")
            #expect(try await Self.send(standIn, "DeleteResourcePolicy", ["ResourceArn": arn]).json == ["RevisionId": "1765000016001"])
            let again = try await Self.send(standIn, "DeleteResourcePolicy", ["ResourceArn": arn])
            #expect(again.status == 200 && again.json == [:])
            #expect(try await Self.send(standIn, "DeleteResourcePolicy", ["ResourceArn": arn, "ExpectedRevisionId": "1"]).code == "PolicyNotFoundException")
            #expect(!local.received.contains { $0.target.contains("ResourcePolicy") })
        }
    }

    @Test("CreateTable's ResourcePolicy is checked and kept, never reaching DynamoDB local, and only once the table is made; deleting the table forgets it, so a table made again under its name has none: catches a policy left on a table that's gone")
    func createTable() async throws {
        try await DynamoDBStandInTableStatusTests.withTables({ _ in }) { standIn, local, _ in
            let policy = Self.policy([Self.statement(actions: ["dynamodb:*"], resources: [Self.arn + "Music"])])
            var body = DynamoDBStandInTableStatusTests.music
            body["ResourcePolicy"] = .string(policy)
            #expect(try await Self.send(standIn, "CreateTable", body).status == 200)
            #expect(local.received.first { $0.target.hasSuffix(".CreateTable") }?.json["ResourcePolicy"] == nil)
            #expect(try await Self.get(standIn, "Music").json["Policy"] == .string(policy))
            #expect(try await Self.send(standIn, "CreateTable", body).code == "ResourceInUseException")

            var other = body
            other["TableName"] = "Other"
            other["ResourcePolicy"] = .string(Self.policy([Self.statement(actions: ["dynamodb:*"], resources: [Self.arn + "Music"])]))
            #expect(try await Self.send(standIn, "CreateTable", other).code == "ValidationException")
            #expect(!local.received.contains { $0.json["TableName"] == "Other" })

            _ = try await Self.send(standIn, "DeleteTable", ["TableName": "Music"])
            #expect(try await Self.get(standIn, "Music").code == "ResourceNotFoundException")
            _ = try await Self.send(standIn, "CreateTable", DynamoDBStandInTableStatusTests.music)
            #expect(try await Self.get(standIn, "Music").code == "PolicyNotFoundException")
        }
    }

    @Test("Policies are refused as AWS refuses them: no ResourceArn or Policy, an index's ARN, a table that isn't there, more than 20 KB, not JSON, no Statement, an Effect that isn't Allow or Deny, another service's action, another table's resource, everyone without a trusted condition, a policy that locks the caller out without ConfirmRemoveSelfResourceAccess, and another account's table: catches policies AWS would refuse working locally")
    func refusals() async throws {
        try await DynamoDBStandInTableStatusTests.withTables({ _ in }) { standIn, _, _ in
            _ = try await Self.send(standIn, "CreateTable", DynamoDBStandInTableStatusTests.music)
            let read = Self.statement(actions: ["dynamodb:GetItem"], resources: [Self.arn + "Music"])
            let noArn = try await Self.send(standIn, "PutResourcePolicy", ["Policy": .string(Self.policy([read]))])
            #expect(noArn.type == "com.amazon.coral.validate#ValidationException" && noArn.message == DynamoDBStandInRules.policyArnMissing.message())
            #expect(try await Self.send(standIn, "PutResourcePolicy", ["ResourceArn": .string(Self.arn + "Music")]).message
                == DynamoDBStandInRules.policyMissing.message())
            #expect(try await Self.put(standIn, "Music/index/byG", Self.policy([read])).message
                == "Invalid ResourceArn provided as input \(Self.arn)Music/index/byG")
            #expect(try await Self.put(standIn, "Nope", Self.policy([read])).code == "ResourceNotFoundException")
            #expect(try await Self.get(standIn, "Nope").code == "ResourceNotFoundException")

            let padded = Self.policy([read]) + String(repeating: " ", count: 20 * 1024)
            #expect(try await Self.put(standIn, "Music", padded).message == DynamoDBStandInRules.policyTooLarge.message(["size": String(padded.utf8.count)]))
            func invalid(_ text: String) async throws -> String? {
                let reply = try await Self.put(standIn, "Music", text)
                return reply.code == "ValidationException" ? reply.message : "\(reply.status) \(reply.text)"
            }
            #expect(try await invalid("not json")?.hasPrefix("Invalid policy document: ") == true)
            #expect(try await invalid(#"{"Version":"2012-10-17"}"#) == "Invalid policy document: the policy has no Statement")
            #expect(try await invalid(Self.policy([Self.statement("Maybe", actions: ["dynamodb:GetItem"], resources: [Self.arn + "Music"])]))?
                .contains("Effect") == true)
            #expect(try await invalid(Self.policy([Self.statement(actions: ["s3:GetObject"], resources: [Self.arn + "Music"])]))?
                .contains("s3:GetObject") == true)
            #expect(try await invalid(Self.policy([Self.statement(actions: ["dynamodb:GetItem"], resources: [Self.arn + "Other"])]))
                == DynamoDBStandInRules.policyResourceMismatch.message(["resource": Self.arn + "Other", "arn": Self.arn + "Music"]))

            let everyone = try await Self.put(standIn, "Music", Self.policy([Self.statement(principal: "*", actions: ["dynamodb:*"], resources: ["*"])]))
            #expect(everyone.code == "AccessDeniedException" && everyone.message == DynamoDBStandInRules.policyPublic.message())
            let wildcard = Self.statement(principal: ["AWS": "*"], actions: ["dynamodb:GetItem"], resources: [Self.arn + "Music"],
                                          condition: ["StringLike": ["aws:PrincipalArn": "arn:aws:iam::*:root"]])
            #expect(try await Self.put(standIn, "Music", Self.policy([wildcard])).code == "AccessDeniedException")
            let trusted = Self.statement(principal: ["AWS": "*"], actions: ["dynamodb:GetItem"], resources: [Self.arn + "Music"],
                                         condition: ["StringEquals": ["aws:PrincipalAccount": "210987654321"]])
            #expect(try await Self.put(standIn, "Music", Self.policy([trusted])).status == 200)
            await standIn.front.settle()

            let lockout = Self.policy([Self.statement("Deny", principal: ["AWS": "arn:aws:iam::123456789012:root"], actions: ["dynamodb:*ResourcePolicy"],
                                                      resources: [Self.arn + "Music"])])
            let refused = try await Self.put(standIn, "Music", lockout)
            #expect(refused.code == "ValidationException" && refused.message
                == DynamoDBStandInRules.policySelfLockout.message(["caller": DynamoDBStandInConfiguration.Account.main.userARN]))
            #expect(try await Self.put(standIn, "Music", lockout, ["ConfirmRemoveSelfResourceAccess": true]).status == 200)
            let denied = try await Self.get(standIn, "Music")
            #expect(denied.code == "AccessDeniedException" && denied.message?.hasSuffix("with an explicit deny in a resource-based policy") == true)

            let other = try await Self.send(standIn, "GetResourcePolicy", ["ResourceArn": "arn:aws:dynamodb:us-east-1:210987654321:table/Music"])
            #expect(other.code == "AccessDeniedException")
        }
    }

    @Test("Another account's caller reaches a table by its ARN only when its policy allows the operation (and the index, for a Query of one), and then the request goes to the owner's tables; an explicit Deny refuses even the owner; a request naming tables of two accounts is a gap; and a table encrypted with the AWS managed key is refused: catches PuggleDB's cross-account browsing working where AWS refuses it, or reading the caller's own table of the same name")
    func crossAccount() async throws {
        try await DynamoDBStandInTableStatusTests.withTables({ _ in }) { standIn, local, _ in
            _ = try await Self.send(standIn, "CreateTable", DynamoDBStandInTableStatusTests.music)
            let key: DynamoDBStandInJSON = ["pk": ["S": "a"]]
            let music = DynamoDBStandInJSON.string(Self.arn + "Music")
            let refused = try await Self.send(standIn, "GetItem", ["TableName": music, "Key": key], keys: Support.extraKeys)
            #expect(refused.code == "AccessDeniedException" && refused.message == DynamoDBStandInRules.otherAccountResource.message([
                "caller": Self.extra.userARN, "operation": "GetItem", "resource": Self.arn + "Music",
            ]))

            let policy = Self.policy([
                Self.statement(actions: ["dynamodb:GetItem", "dynamodb:query", "dynamodb:Describe*"], resources: [Self.arn + "Music", Self.arn + "Music/index/byG"]),
                Self.statement("Deny", principal: ["AWS": "123456789012"], actions: ["dynamodb:DeleteItem"], resources: [Self.arn + "Music"]),
            ])
            #expect(try await Self.put(standIn, "Music", policy).status == 200)
            let read = try await Self.send(standIn, "GetItem", ["TableName": music, "Key": key], keys: Support.extraKeys)
            #expect(read.status == 200, "\(read.text)")
            let sent = try #require(local.received.last { $0.target.hasSuffix(".GetItem") })
            #expect(sent.accessKeyID == DynamoDBStandInLocalLink.partitionKey(ofAccount: "123456789012"))
            #expect(sent.json["TableName"] == .string(DynamoDBStandInRewrite.localARNPrefix + "table/Music"))
            #expect(try await Self.send(standIn, "Query", ["TableName": music, "IndexName": "byG", "KeyConditionExpression": "g = :g",
                                                           "ExpressionAttributeValues": [":g": ["S": "x"]]], keys: Support.extraKeys).status == 200)
            #expect(try await Self.send(standIn, "PutItem", ["TableName": music, "Item": key], keys: Support.extraKeys).code == "AccessDeniedException")
            #expect(try await Self.send(standIn, "Scan", ["TableName": music, "IndexName": "other"], keys: Support.extraKeys).code == "AccessDeniedException")

            let denied = try await Self.send(standIn, "DeleteItem", ["TableName": "Music", "Key": key])
            #expect(denied.code == "AccessDeniedException" && denied.message == DynamoDBStandInRules.policyExplicitDeny.message([
                "caller": DynamoDBStandInConfiguration.Account.main.userARN, "operation": "DeleteItem", "resource": Self.arn + "Music",
            ]))
            #expect(try await Self.send(standIn, "PutItem", ["TableName": "Music", "Item": key]).status == 200)

            let items = DynamoDBStandInJSON.object([Self.arn + "Music": ["Keys": [key]], "Mine": ["Keys": [key]]])
            let mixed = try await Self.send(standIn, "BatchGetItem", ["RequestItems": items], keys: Support.extraKeys)
            #expect(mixed.code == "UnknownOperationException" && mixed.message == DynamoDBStandInRules.gapSentence(DynamoDBStandInRules.policyMixedAccounts))

            var locked = DynamoDBStandInTableStatusTests.music
            locked["TableName"] = "Locked"
            locked["SSESpecification"] = ["Enabled": true, "SSEType": "KMS"]
            #expect(try await Self.send(standIn, "CreateTable", locked).status == 200)
            #expect(try await Self.put(standIn, "Locked", Self.policy([Self.statement(actions: ["dynamodb:GetItem"], resources: [Self.arn + "Locked"])])).status == 200)
            let managed = try await Self.send(standIn, "GetItem", ["TableName": .string(Self.arn + "Locked"), "Key": key], keys: Support.extraKeys)
            #expect(managed.code == "AccessDeniedException" && managed.message == DynamoDBStandInRules.policyManagedKey.message([
                "caller": Self.extra.userARN, "operation": "GetItem", "resource": Self.arn + "Locked",
            ]))
        }
    }

    @Test("A statement names a caller by everyone, its account's ID or root, its ARN, or a role session's role; actions match with wildcards in any case and resources with wildcards; a Deny wins; a statement with a Condition takes no part: catches policy decisions that differ from IAM's")
    func decisions() {
        let user = DynamoDBStandInCaller(account: "210987654321", accessKeyID: "AKIA", arn: "arn:aws:iam::210987654321:user/reader", userID: "AIDA",
                                         isTemporary: false)
        let session = DynamoDBStandInCaller(account: "210987654321", accessKeyID: "ASIA", arn: "arn:aws:sts::210987654321:assumed-role/Reader/s1",
                                            userID: "AROA:s1", isTemporary: true)
        let table = Self.arn + "Music"
        func decide(_ statements: [DynamoDBStandInJSON], _ caller: DynamoDBStandInCaller = user, action: String = "dynamodb:GetItem",
                    resource: String = table) -> Policies.Decision {
            Policies.decision(.object(["Statement": .array(statements)]), caller: caller, action: action, resource: resource)
        }
        for principal: DynamoDBStandInJSON in ["*", ["AWS": "*"], ["AWS": "210987654321"], ["AWS": "arn:aws:iam::210987654321:root"],
                                               ["AWS": ["x", "arn:aws:iam::210987654321:user/reader"]]] {
            #expect(decide([Self.statement(principal: principal, actions: ["dynamodb:GetItem"], resources: [table])]) == .allow, "\(principal)")
        }
        #expect(decide([Self.statement(principal: ["AWS": "arn:aws:iam::210987654321:role/Reader"], actions: ["dynamodb:Get*"], resources: [table])],
                       session) == .allow)
        #expect(decide([Self.statement(principal: ["AWS": "arn:aws:iam::210987654321:role/Reader"], actions: ["dynamodb:Get*"], resources: [table])])
            == .none)
        #expect(decide([Self.statement(principal: ["AWS": "111122223333"], actions: ["dynamodb:GetItem"], resources: [table])]) == .none)
        #expect(decide([Self.statement(actions: ["DynamoDB:getitem"], resources: ["arn:aws:dynamodb:*:123456789012:table/Mu?ic"])]) == .allow)
        #expect(decide([Self.statement(actions: ["dynamodb:PutItem"], resources: [table])]) == .none)
        #expect(decide([Self.statement(actions: ["dynamodb:*"], resources: [table + "/index/*"])]) == .none)
        #expect(decide([Self.statement(actions: ["dynamodb:*"], resources: ["*"]), Self.statement("Deny", actions: ["dynamodb:GetItem"], resources: [table])])
            == .deny)
        #expect(decide([Self.statement(actions: ["dynamodb:*"], resources: ["*"], condition: ["Bool": ["aws:SecureTransport": "true"]])]) == .none)
        #expect(Policies.wildcard("a*b*c", matches: "aXXbYc", ignoringCase: false) && !Policies.wildcard("a*b", matches: "aXc", ignoringCase: false))
    }

    @Test("Every resource-based policy rule cites its pages and names the run sheet's question unless the page has the words: catches a policy behavior nobody can check against AWS")
    func rulesAreDocumented() {
        let rules = DynamoDBStandInRules.table.filter { $0.id.hasPrefix("policies.") }
        #expect(rules.count == 17)
        for rule in rules {
            #expect(!rule.sources.isEmpty && rule.sources.allSatisfy { $0.hasPrefix("https://docs.aws.amazon.com/") }, "\(rule.id)")
            #expect(rule.isDocumentedText || rule.runSheet != nil, "\(rule.id)")
        }
    }
}
