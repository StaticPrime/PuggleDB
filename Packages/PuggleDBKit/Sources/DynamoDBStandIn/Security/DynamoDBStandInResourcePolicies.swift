import Foundation
import os

/// Resource-based policies on tables and streams [rbp]: PutResourcePolicy, GetResourcePolicy and DeleteResourcePolicy,
/// which DynamoDB local refuses, and CreateTable's `ResourcePolicy`, which the stand-in takes off before DynamoDB local
/// sees it; and what they allow.
///
/// A request that names another account's table or stream by its ARN reaches that account's table when the
/// resource's policy allows the caller the action and nothing in it denies it, as AWS's cross-account access does
/// [cross]; the request then counts against the owner's table (its capacity, its metrics). An explicit Deny that
/// matches the caller refuses the request, the owner's own included. Statements with a Condition, NotPrincipal,
/// NotAction or NotResource are kept but take no part in these decisions, as the stand-in doesn't evaluate them.
///
/// A policy is checked when it's put: at most 20 KB with white space, a JSON document whose statements each have an
/// Effect, a principal, an action and a resource; actions DynamoDB's own; resources that name the table (or its
/// indexes) or the stream it's put on; and not public, as block public access refuses [bpa]. It applies at once
/// (AWS's is eventually consistent), and a changed policy can't be changed again for `updateSeconds` [considerations].
/// Deleting a table forgets its policy and its streams'.
///
/// [rbp] https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/access-control-resource-based.html
/// [cross] https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/rbac-cross-account-access.html
/// [bpa] https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/rbac-bpa-rbp.html
/// [considerations] https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/rbac-considerations.html
package final class DynamoDBStandInResourcePolicies: DynamoDBStandInAreaState {
    /// A table or stream of an account in a region: its ARN's resource part, "table/Music" or "table/Music/stream/…".
    package struct Key: Sendable, Hashable {
        package var account: String
        package var region: String
        package var resource: String

        package init(account: String, region: String, resource: String) {
            self.account = account
            self.region = region
            self.resource = resource
        }

        /// Its ARN.
        package var arn: String { DynamoDBStandInRewrite.arnPrefix(region: region, account: account) + resource }
    }

    /// A policy as it was put.
    package struct Policy: Sendable {
        package var text: String
        package var document: DynamoDBStandInJSON
        package var revision: String
        package var changed: Date
    }

    /// What a policy says about one request.
    package enum Decision: Sendable, Equatable {
        case allow
        case deny
        case none
    }

    private struct Storage {
        var policies: [Key: Policy] = [:]
        /// CreateTable's policies, by request ID, until DynamoDB local has made the table.
        var pending: [String: (key: Key, policy: Policy)] = [:]
    }

    private let storage = OSAllocatedUnfairLock(initialState: Storage())

    package init() {}

    /// The most a policy may be, white space counted.
    static let maximumBytes = 20 * 1024
    /// How long after a change a resource's policy can't be changed again [considerations].
    static let updateSeconds: TimeInterval = 15
    /// The condition keys that keep a statement with a public principal from being public [bpa].
    static let trustedConditionKeys: Set<String> = [
        "aws:principalaccount", "aws:principalarn", "aws:principalorgid", "aws:principalorgpaths", "aws:sourceaccount", "aws:sourcearn",
        "aws:sourcevpc", "aws:sourcevpce", "aws:userid", "aws:principalservicename", "aws:principalservicenameslist",
        "aws:principalisawsservice", "aws:ec2instancesourcevpc", "aws:sourceorgid", "aws:sourceorgpaths",
    ]

    /// A resource's policy, if it has one.
    package func policy(_ key: Key) -> Policy? {
        storage.withLock { $0.policies[key] }
    }

    // MARK: Hooks

    package static let operations: [String: DynamoDBStandInOperation] = [
        DynamoDBStandInRouter.dynamoDBPrefix + ".PutResourcePolicy": put,
        DynamoDBStandInRouter.dynamoDBPrefix + ".GetResourcePolicy": get,
        DynamoDBStandInRouter.dynamoDBPrefix + ".DeleteResourcePolicy": delete,
    ]

    /// The request filter, first of all: CreateTable's ResourcePolicy is checked and kept aside; a request naming
    /// another account's resource goes to that account when its policy allows it; an explicit Deny refuses.
    package static let filter: DynamoDBStandInRequestFilter = { call in
        guard [DynamoDBStandInRouter.dynamoDBPrefix, DynamoDBStandInRouter.streamsPrefix].contains(call.prefix) else { return nil }
        if call.operation == "CreateTable", let text = call.body["ResourcePolicy"] {
            try takePolicy(text, from: &call)
            return nil
        }
        try authorize(&call)
        return nil
    }

    /// The observer: a made table's policy is kept; a deleted table's and its streams' are forgotten.
    package static let observe: DynamoDBStandInObserver = { call, status, _ in
        guard call.prefix == DynamoDBStandInRouter.dynamoDBPrefix else { return }
        let state = call.front.state(DynamoDBStandInResourcePolicies.self)
        let requestID = call.requestID
        let account = call.account
        let region = call.region
        switch call.operation {
        case "CreateTable":
            state.storage.withLock { storage in
                guard let pending = storage.pending.removeValue(forKey: requestID), status == 200 else { return }
                storage.policies[pending.key] = pending.policy
            }
        case "DeleteTable" where status == 200:
            guard let table = DynamoDBStandInRewrite.table(in: call.body) else { return }
            state.storage.withLock { storage in
                for key in storage.policies.keys where key.account == account && key.region == region
                    && (key.resource == "table/" + table || key.resource.hasPrefix("table/\(table)/stream/")) {
                    storage.policies[key] = nil
                }
            }
        default:
            break
        }
    }

    /// The settler: the policy of every table and stream `scope` names can be changed again now.
    package static let settle: DynamoDBStandInSettler = { front, scope in
        front.state(DynamoDBStandInResourcePolicies.self).storage.withLock { storage in
            for key in storage.policies.keys where scope.contains(arn: key.arn) { storage.policies[key]?.changed = .distantPast }
        }
    }

    // MARK: Operations

    /// PutResourcePolicy [put].
    static func put(_ call: DynamoDBStandInCall) async throws -> DynamoDBStandInReply {
        let key = try await resource(of: call)
        guard let text = call.body["Policy"]?.string else { throw DynamoDBStandInRules.policyMissing.error() }
        let document = try check(text, for: key)
        try refuseDenied(call, action: "PutResourcePolicy", key: key)
        if decision(document, caller: call.caller, action: "dynamodb:PutResourcePolicy", resource: key.arn) == .deny,
           call.body["ConfirmRemoveSelfResourceAccess"]?.bool != true {
            throw DynamoDBStandInRules.policySelfLockout.error(["caller": call.caller.arn])
        }
        let expected = call.body["ExpectedRevisionId"]?.string
        let now = call.front.registry.now
        let state = call.front.state(DynamoDBStandInResourcePolicies.self)
        let outcome = state.storage.withLock { storage -> Result<String, DynamoDBStandInError> in
            let current = storage.policies[key]
            if let expected, expected == "NO_POLICY" ? current != nil : current?.revision != expected {
                return .failure(DynamoDBStandInRules.policyRevisionMismatch.error(["arn": key.arn]))
            }
            if let current, current.text == text { return .success(current.revision) }
            if let current, now.timeIntervalSince(current.changed) < updateSeconds {
                return .failure(DynamoDBStandInRules.policyBusy.error(["arn": key.arn]))
            }
            var milliseconds = Int64(now.timeIntervalSince1970 * 1000)
            if let previous = current.flatMap({ Int64($0.revision) }), milliseconds <= previous { milliseconds = previous + 1 }
            let revision = String(milliseconds)
            storage.policies[key] = Policy(text: text, document: document, revision: revision, changed: now)
            return .success(revision)
        }
        return .json(["RevisionId": .string(try outcome.get())])
    }

    /// GetResourcePolicy [get].
    static func get(_ call: DynamoDBStandInCall) async throws -> DynamoDBStandInReply {
        let key = try await resource(of: call)
        try refuseDenied(call, action: "GetResourcePolicy", key: key)
        guard let policy = call.front.state(DynamoDBStandInResourcePolicies.self).policy(key) else {
            throw DynamoDBStandInRules.policyNotFound.error(["arn": key.arn])
        }
        return .json(["Policy": .string(policy.text), "RevisionId": .string(policy.revision)])
    }

    /// DeleteResourcePolicy [delete]: without a policy, an empty reply unless a revision was expected.
    static func delete(_ call: DynamoDBStandInCall) async throws -> DynamoDBStandInReply {
        let key = try await resource(of: call)
        try refuseDenied(call, action: "DeleteResourcePolicy", key: key)
        let expected = call.body["ExpectedRevisionId"]?.string
        let outcome = call.front.state(DynamoDBStandInResourcePolicies.self).storage.withLock { storage -> Result<String?, DynamoDBStandInError> in
            let current = storage.policies[key]
            if let expected, current?.revision != expected {
                return .failure(current == nil ? DynamoDBStandInRules.policyNotFound.error(["arn": key.arn])
                                               : DynamoDBStandInRules.policyRevisionMismatch.error(["arn": key.arn]))
            }
            storage.policies[key] = nil
            return .success(current?.revision)
        }
        return .json(.object((try outcome.get()).map { ["RevisionId": .string($0)] } ?? [:]))
    }

    /// The table or stream `ResourceArn` names: one of the caller's own, in the request's region, that's there.
    static func resource(of call: DynamoDBStandInCall) async throws -> Key {
        guard let text = call.body["ResourceArn"]?.string, !text.isEmpty else { throw DynamoDBStandInRules.policyArnMissing.error() }
        guard let arn = DynamoDBStandInRewrite.ARN(text), let table = arn.table,
              arn.resource == "table/" + table || arn.resource.hasPrefix("table/\(table)/stream/") else {
            throw DynamoDBStandInRules.policyInvalidArn.error(["arn": text])
        }
        try call.front.refuseOtherResources(call)
        let isStream = arn.resource != "table/" + table
        do {
            if isStream {
                _ = try await call.front.local("DescribeStream", ["StreamArn": .string(text)], account: call.account, region: call.region,
                                               prefix: DynamoDBStandInRouter.streamsPrefix)
            } else {
                _ = try await call.front.local("DescribeTable", ["TableName": .string(table)], account: call.account, region: call.region)
            }
        } catch where error.code == "ResourceNotFoundException" {
            throw DynamoDBStandInRules.policyResourceNotFound.error(["arn": text])
        }
        return Key(account: call.account, region: call.region, resource: arn.resource)
    }

    /// Refuses an owned operation on `key` that its own policy denies the caller.
    static func refuseDenied(_ call: DynamoDBStandInCall, action: String, key: Key) throws(DynamoDBStandInError) {
        guard let policy = call.front.state(DynamoDBStandInResourcePolicies.self).policy(key),
              decision(policy.document, caller: call.caller, action: "dynamodb:" + action, resource: key.arn) == .deny else { return }
        throw DynamoDBStandInRules.policyExplicitDeny.error(["caller": call.caller.arn, "operation": action, "resource": key.arn])
    }

    // MARK: Checking a policy

    /// `text` checked as AWS checks a policy for `key`: its document.
    static func check(_ text: String, for key: Key) throws(DynamoDBStandInError) -> DynamoDBStandInJSON {
        guard text.utf8.count <= maximumBytes else { throw DynamoDBStandInRules.policyTooLarge.error(["size": String(text.utf8.count)]) }
        guard let document = DynamoDBStandInJSON(data: Data(text.utf8)), document.object != nil else {
            throw DynamoDBStandInRules.policyInvalid.error(["reason": "the policy isn't a JSON object"])
        }
        let statements = statements(of: document)
        guard !statements.isEmpty else { throw DynamoDBStandInRules.policyInvalid.error(["reason": "the policy has no Statement"]) }
        for statement in statements {
            guard ["Allow", "Deny"].contains(statement["Effect"]?.string ?? "") else {
                throw DynamoDBStandInRules.policyInvalid.error(["reason": "a statement's Effect isn't Allow or Deny"])
            }
            guard statement["Principal"] != nil || statement["NotPrincipal"] != nil else {
                throw DynamoDBStandInRules.policyInvalid.error(["reason": "a statement has no Principal"])
            }
            guard statement["Action"] != nil || statement["NotAction"] != nil else {
                throw DynamoDBStandInRules.policyInvalid.error(["reason": "a statement has no Action"])
            }
            guard statement["Resource"] != nil || statement["NotResource"] != nil else {
                throw DynamoDBStandInRules.policyInvalid.error(["reason": "a statement has no Resource"])
            }
            for action in strings(statement["Action"] ?? statement["NotAction"]) where action != "*" && !action.lowercased().hasPrefix("dynamodb:") {
                throw DynamoDBStandInRules.policyInvalid.error(["reason": "\(action) isn't one of DynamoDB's actions"])
            }
            for resource in strings(statement["Resource"]) where !matches(resource, key: key) {
                throw DynamoDBStandInRules.policyResourceMismatch.error(["resource": resource, "arn": key.arn])
            }
            if statement["Effect"]?.string == "Allow", isPublic(statement) { throw DynamoDBStandInRules.policyPublic.error() }
        }
        return document
    }

    /// Whether a policy's `resource` names `key`, or one of its indexes when it's a table.
    static func matches(_ resource: String, key: Key) -> Bool {
        wildcard(resource, matches: key.arn, ignoringCase: false) || !key.resource.contains("/stream/") && resource.hasPrefix(key.arn + "/index/")
    }

    /// Whether an Allow statement grants public access [bpa]: a principal of `*` without a trusted condition key whose
    /// values have no wildcards or variables (and, for aws:PrincipalIsAWSService, are true).
    static func isPublic(_ statement: DynamoDBStandInJSON) -> Bool {
        let principal = statement["Principal"]
        let isEveryone = principal?.string == "*" || strings(principal?["AWS"]).contains("*")
        guard isEveryone else { return false }
        for (_, keys) in statement["Condition"]?.object ?? [:] {
            for (key, value) in keys.object ?? [:] where trustedConditionKeys.contains(key.lowercased()) {
                let values = value.bool.map { [String($0)] } ?? strings(value)
                guard !values.isEmpty, !values.contains(where: { $0.contains("*") || $0.contains("?") || $0.contains("${") }) else { continue }
                if key.lowercased() == "aws:principalisawsservice", values != ["true"] { continue }
                return false
            }
        }
        return true
    }

    /// A policy's statements: its Statement, one or a list.
    static func statements(of document: DynamoDBStandInJSON) -> [DynamoDBStandInJSON] {
        guard let statement = document["Statement"] else { return [] }
        return statement.array ?? (statement.object != nil ? [statement] : [])
    }

    /// A string-or-list member's strings.
    static func strings(_ json: DynamoDBStandInJSON?) -> [String] {
        guard let json else { return [] }
        return json.string.map { [$0] } ?? (json.array ?? []).compactMap(\.string)
    }

    // MARK: Deciding

    /// What `document` says about `caller` doing `action` ("dynamodb:GetItem") on `resource` (an ARN): an explicit Deny
    /// wins over an Allow. Statements with a Condition, NotPrincipal, NotAction or NotResource take no part.
    package static func decision(_ document: DynamoDBStandInJSON, caller: DynamoDBStandInCaller, action: String, resource: String) -> Decision {
        var allowed = false
        for statement in statements(of: document) {
            guard statement["Condition"] == nil, statement["NotPrincipal"] == nil, statement["NotAction"] == nil, statement["NotResource"] == nil,
                  names(statement["Principal"], caller: caller),
                  strings(statement["Action"]).contains(where: { wildcard($0, matches: action, ignoringCase: true) }),
                  strings(statement["Resource"]).contains(where: { wildcard($0, matches: resource, ignoringCase: false) }) else { continue }
            if statement["Effect"]?.string == "Deny" { return .deny }
            allowed = true
        }
        return allowed ? .allow : .none
    }

    /// Whether a statement's Principal names `caller`: everyone, its account (the ID or the root ARN), its ARN, or for
    /// a role session the role.
    static func names(_ principal: DynamoDBStandInJSON?, caller: DynamoDBStandInCaller) -> Bool {
        if principal?.string == "*" { return true }
        let partition = caller.arn.split(separator: ":").dropFirst().first.map(String.init) ?? "aws"
        let role = roleARN(of: caller)
        for name in strings(principal?["AWS"]) {
            if name == "*" || name == caller.account || name == "arn:\(partition):iam::\(caller.account):root" || name == caller.arn { return true }
            if let role, name == role.arn || (name.hasPrefix("arn:\(partition):iam::\(caller.account):role/") && name.hasSuffix("/" + role.name)) {
                return true
            }
        }
        return false
    }

    /// The role a role session's ARN ("arn:aws:sts::123456789012:assumed-role/Role/session") belongs to.
    static func roleARN(of caller: DynamoDBStandInCaller) -> (arn: String, name: String)? {
        let parts = caller.arn.split(separator: ":", maxSplits: 5, omittingEmptySubsequences: false)
        guard parts.count == 6, parts[2] == "sts", parts[5].hasPrefix("assumed-role/") else { return nil }
        let path = parts[5].dropFirst("assumed-role/".count).split(separator: "/")
        guard let name = path.first else { return nil }
        return ("arn:\(parts[1]):iam::\(parts[4]):role/\(name)", String(name))
    }

    /// Whether `pattern` (with `*` for any run of characters and `?` for one) matches `text`.
    static func wildcard(_ pattern: String, matches text: String, ignoringCase: Bool) -> Bool {
        let pattern = Array(ignoringCase ? pattern.lowercased() : pattern)
        let text = Array(ignoringCase ? text.lowercased() : text)
        var p = 0
        var t = 0
        var star = -1
        var mark = 0
        while t < text.count {
            if p < pattern.count, pattern[p] == "?" || pattern[p] == text[t] {
                p += 1
                t += 1
            } else if p < pattern.count, pattern[p] == "*" {
                star = p
                mark = t
                p += 1
            } else if star >= 0 {
                p = star + 1
                mark += 1
                t = mark
            } else {
                return false
            }
        }
        while p < pattern.count, pattern[p] == "*" { p += 1 }
        return p == pattern.count
    }

    // MARK: Requests

    /// One resource a request reaches: its owner, its policy's key, and the ARN the policy is matched against (an
    /// index's for Query and Scan of one).
    struct Reached {
        var key: Key
        var arn: String
    }

    /// The tables and streams `call` reaches, a name being the caller's own table.
    static func reached(_ call: DynamoDBStandInCall) -> [Reached] {
        let body = call.body
        var texts: [String] = []
        for member in ["TableName", "TableArn", "ResourceArn", "StreamArn", "SourceTableArn"] {
            if let text = body[member]?.string { texts.append(text) }
        }
        if let iterator = body["ShardIterator"]?.string { texts.append(String(iterator.prefix { $0 != "|" })) }
        texts += (body["RequestItems"]?.object ?? [:]).keys.sorted()
        for action in body["TransactItems"]?.array ?? [] {
            for (_, value) in action.object ?? [:] {
                if let name = value["TableName"]?.string { texts.append(name) }
            }
        }
        var reached: [Reached] = []
        for text in texts {
            let arn = DynamoDBStandInRewrite.ARN(text)
            guard let table = arn?.table ?? (text.hasPrefix("arn:") ? nil : text) else { continue }
            let account = arn?.account ?? call.caller.account
            let region = arn?.region ?? call.region
            let isStream = arn?.resource.contains("/stream/") == true
            let resource = isStream ? (arn?.resource ?? "") : "table/" + table
            let key = Key(account: account, region: region, resource: resource)
            var matched = key.arn
            if !isStream, ["Query", "Scan"].contains(call.operation), let index = body["IndexName"]?.string { matched += "/index/" + index }
            reached.append(Reached(key: key, arn: matched))
        }
        return reached
    }

    /// Checks `call` against the policies of what it reaches: an explicit Deny refuses it; another account's resource
    /// needs an Allow, and then the request goes to that account.
    static func authorize(_ call: inout DynamoDBStandInCall) throws(DynamoDBStandInError) {
        let reached = reached(call)
        guard !reached.isEmpty else { return }
        let owners = Set(reached.map(\.key.account))
        guard owners.count == 1, let owner = owners.first else {
            throw DynamoDBStandInRules.gap(DynamoDBStandInRules.policyMixedAccounts)
        }
        let isOther = owner != call.caller.account
        let state = call.front.state(DynamoDBStandInResourcePolicies.self)
        for item in reached where item.key.region == call.region {
            let decided = state.policy(item.key).map { decision($0.document, caller: call.caller, action: "dynamodb:" + call.operation, resource: item.arn) }
            if decided == .deny {
                throw DynamoDBStandInRules.policyExplicitDeny.error(["caller": call.caller.arn, "operation": call.operation, "resource": item.arn])
            }
            if isOther, decided != .allow {
                throw DynamoDBStandInRules.otherAccountResource.error(["caller": call.caller.arn, "operation": call.operation, "resource": item.arn])
            }
        }
        guard isOther, reached.allSatisfy({ $0.key.region == call.region }) else { return }
        for item in reached {
            let table = String(item.key.resource.dropFirst("table/".count).split(separator: "/").first ?? "")
            let settings = call.front.state(DynamoDBStandInTableSettings.self)
                .settings(of: DynamoDBStandInTableSettings.Key(account: owner, region: call.region, table: table))
            let keys = call.front.state(DynamoDBStandInKMS.self).keys(account: owner, region: call.region)
            if let keyARN = settings.keyARN, keys.contains(where: { $0.arn == keyARN && $0.manager == "AWS" }) {
                throw DynamoDBStandInRules.policyManagedKey.error(["caller": call.caller.arn, "operation": call.operation, "resource": item.arn])
            }
        }
        call.resourceAccount = owner
    }

    /// CreateTable's ResourcePolicy, checked for the table it makes and kept aside until DynamoDB local has made it.
    static func takePolicy(_ json: DynamoDBStandInJSON, from call: inout DynamoDBStandInCall) throws(DynamoDBStandInError) {
        guard let text = json.string, let table = DynamoDBStandInRewrite.table(in: call.body) else {
            throw DynamoDBStandInRules.policyInvalid.error(["reason": "ResourcePolicy isn't a string"])
        }
        let key = Key(account: call.account, region: call.region, resource: "table/" + table)
        let document = try check(text, for: key)
        let now = call.front.registry.now
        let policy = Policy(text: text, document: document, revision: String(Int64(now.timeIntervalSince1970 * 1000)), changed: now)
        let requestID = call.requestID
        call.front.state(DynamoDBStandInResourcePolicies.self).storage.withLock { storage in
            if storage.pending.count >= 1000 { storage.pending = [:] }
            storage.pending[requestID] = (key, policy)
        }
        call.body["ResourcePolicy"] = nil
    }
}
