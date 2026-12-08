import AuroraStandIn
import Foundation
import os

/// One fault rule: which requests it matches, after how many and how many times it acts, how likely it is to act, and
/// what it does. Rules come from `--faults <file.json>` or the control endpoint's `POST faults`, as JSON:
///
///     {"id":"t1","match":{"service":"dynamodb","operation":"Query","table":"Music"},"after":0,"count":3,
///      "probability":1.0,"action":"throttle","code":"ProvisionedThroughputExceededException",
///      "reason":"TableReadProvisionedThroughputExceeded"}
///
/// `match` members (`service`, `operation`, `table`, `index`, `region`, `account`) are each a text or a list of texts;
/// one left out or null matches anything. `service` is the signing name ("dynamodb", "sts", "s3"), or "streams" for
/// DynamoDB Streams alone. `after` matching requests go by first; then at most `count` (none: no limit) are acted on,
/// each with `probability` (1 when left out), drawn from the run's seeded generator (`--seed`).
package struct DynamoDBStandInFaultRule: Sendable, Hashable {
    /// What a rule does.
    package enum Action: String, Sendable, Hashable, CaseIterable {
        /// A throttling error with its reasons (§4.3): `code` ProvisionedThroughputExceededException (the default),
        /// RequestLimitExceeded or ThrottlingException, `reason` as `<Table|Index><Read|Write><limit>`.
        case throttle
        /// An error: `code`, `status` (400 unless given) and `message`; InternalServerError (500) when there's no code.
        case error
        /// The connection closes with no reply.
        case drop
        /// The status line and headers are sent, then the connection is reset before the body.
        case reset
        /// The request waits `ms` milliseconds (1,000 unless given), then is answered as usual.
        case delay
        /// No reply for `ms` milliseconds (10 minutes unless given), then the connection closes.
        case stall
        /// The reply's `x-amz-crc32` doesn't match its body.
        case crc
        /// The request's keys are taken as expired: ExpiredTokenException.
        case expire
        /// The item is in another transaction: TransactionConflictException, or for TransactWriteItems and
        /// TransactGetItems a TransactionCanceledException whose first reason is TransactionConflict.
        case conflict
    }

    /// Which requests a rule matches: nil matches anything.
    package struct Match: Sendable, Hashable {
        package var services: [String]?
        package var operations: [String]?
        package var tables: [String]?
        package var indexes: [String]?
        package var regions: [String]?
        package var accounts: [String]?

        package init(services: [String]? = nil, operations: [String]? = nil, tables: [String]? = nil, indexes: [String]? = nil,
                     regions: [String]? = nil, accounts: [String]? = nil) {
            self.services = services
            self.operations = operations
            self.tables = tables
            self.indexes = indexes
            self.regions = regions
            self.accounts = accounts
        }
    }

    package var id: String
    package var match: Match
    package var after: Int
    package var count: Int?
    package var probability: Double
    package var action: Action
    package var code: String?
    package var reason: String?
    package var status: Int?
    package var message: String?
    package var milliseconds: Int?

    package init(id: String, match: Match = Match(), after: Int = 0, count: Int? = nil, probability: Double = 1, action: Action, code: String? = nil,
                 reason: String? = nil, status: Int? = nil, message: String? = nil, milliseconds: Int? = nil) {
        self.id = id
        self.match = match
        self.after = after
        self.count = count
        self.probability = probability
        self.action = action
        self.code = code
        self.reason = reason
        self.status = status
        self.message = message
        self.milliseconds = milliseconds
    }

    /// Why rules couldn't be read, in a sentence.
    package struct ReadError: Error, Sendable, CustomStringConvertible {
        package var description: String
    }

    /// The throttling codes a `throttle` rule may send.
    package static let throttleCodes = ["ProvisionedThroughputExceededException", "RequestLimitExceeded", "ThrottlingException"]

    /// Rules from JSON: a list of rules, `{"rules": [...]}`, or one rule. Throws a sentence naming the rule and member
    /// that's wrong.
    package static func rules(from data: Data) throws(ReadError) -> [DynamoDBStandInFaultRule] {
        guard let json = DynamoDBStandInJSON(data: data) else { throw ReadError(description: "The fault rules aren't JSON.") }
        let list: [DynamoDBStandInJSON]
        if let array = json.array {
            list = array
        } else if let array = json["rules"]?.array {
            list = array
        } else if json["action"] != nil {
            list = [json]
        } else {
            throw ReadError(description: "The fault rules are a list of rules, {\"rules\": [...]}, or one rule.")
        }
        var rules: [DynamoDBStandInFaultRule] = []
        for (index, member) in list.enumerated() {
            rules.append(try rule(member, position: index + 1))
        }
        let ids = rules.map(\.id)
        if let repeated = ids.first(where: { id in ids.filter { $0 == id }.count > 1 }) {
            throw ReadError(description: "Two fault rules have the ID “\(repeated)”.")
        }
        return rules
    }

    private static func rule(_ json: DynamoDBStandInJSON, position: Int) throws(ReadError) -> DynamoDBStandInFaultRule {
        guard json.object != nil else { throw ReadError(description: "Fault rule \(position) isn't an object.") }
        let id = json["id"]?.string ?? "fault-\(position)"
        func fail(_ text: String) -> ReadError { ReadError(description: "Fault rule “\(id)”: \(text)") }
        guard let actionText = json["action"]?.string else { throw fail("“action” is missing.") }
        guard let action = Action(rawValue: actionText) else {
            throw fail("“\(actionText)” isn't an action; use one of \(Action.allCases.map(\.rawValue).joined(separator: ", ")).")
        }
        func texts(_ value: DynamoDBStandInJSON?, _ name: String) throws(ReadError) -> [String]? {
            guard let value, value != .null else { return nil }
            if let text = value.string { return [text] }
            if let array = value.array {
                let strings = array.compactMap(\.string)
                if strings.count == array.count { return strings }
            }
            throw fail("“match.\(name)” is a text or a list of texts.")
        }
        func number(_ name: String) throws(ReadError) -> Double? {
            guard let value = json[name], value != .null else { return nil }
            if case .number(let text) = value, let number = Double(text) { return number }
            throw fail("“\(name)” is a number.")
        }
        let matching = json["match"] ?? .object([:])
        guard matching.object != nil else { throw fail("“match” is an object.") }
        let match = Match(services: try texts(matching["service"], "service"), operations: try texts(matching["operation"], "operation"),
                          tables: try texts(matching["table"], "table"), indexes: try texts(matching["index"], "index"),
                          regions: try texts(matching["region"], "region"), accounts: try texts(matching["account"], "account"))
        let after = try number("after") ?? 0
        let count = try number("count")
        let probability = try number("probability") ?? 1
        let status = try number("status")
        let milliseconds = try number("ms")
        guard after >= 0, after == after.rounded() else { throw fail("“after” is a whole number, 0 or more.") }
        if let count, count < 0 || count != count.rounded() { throw fail("“count” is a whole number, 0 or more.") }
        guard (0...1).contains(probability) else { throw fail("“probability” is from 0 to 1.") }
        if let status, !(100...599).contains(status) { throw fail("“status” is an HTTP status, 100 to 599.") }
        if let milliseconds, milliseconds < 0 { throw fail("“ms” is 0 or more.") }
        let code = json["code"]?.string
        if action == .throttle, let code, !throttleCodes.contains(code) {
            throw fail("a throttle's “code” is one of \(throttleCodes.joined(separator: ", ")).")
        }
        return DynamoDBStandInFaultRule(id: id, match: match, after: Int(after), count: count.map { Int($0) }, probability: probability, action: action,
                                        code: code, reason: json["reason"]?.string, status: status.map { Int($0) }, message: json["message"]?.string,
                                        milliseconds: milliseconds.map { Int($0) })
    }

    /// Whether the rule matches a request.
    func matches(service: String, isStreams: Bool, operation: String, tables: [String], index: String?, region: String, account: String) -> Bool {
        if action == .conflict, service != "dynamodb" || isStreams { return false }
        if let services = match.services, !services.contains(where: { $0 == service && !($0 == "dynamodb" && isStreams) || $0 == "streams" && isStreams }) {
            return false
        }
        if let operations = match.operations, !operations.contains(operation) { return false }
        if let wanted = match.tables, !tables.contains(where: wanted.contains) { return false }
        if let indexes = match.indexes, !indexes.contains(where: { $0 == index }) { return false }
        if let regions = match.regions, !regions.contains(region) { return false }
        if let accounts = match.accounts, !accounts.contains(account) { return false }
        return true
    }

    /// The rule as JSON, with how often it has matched and acted.
    func json(seen: Int, acted: Int) -> DynamoDBStandInJSON {
        func list(_ values: [String]?) -> DynamoDBStandInJSON { values.map { .array($0.map(DynamoDBStandInJSON.string)) } ?? .null }
        var object: [String: DynamoDBStandInJSON] = [
            "id": .string(id), "action": .string(action.rawValue), "after": .number(String(after)), "probability": .number(String(probability)),
            "match": .object(["service": list(match.services), "operation": list(match.operations), "table": list(match.tables),
                              "index": list(match.indexes), "region": list(match.regions), "account": list(match.accounts)]),
            "matched": .number(String(seen)), "acted": .number(String(acted)),
        ]
        object["count"] = count.map { .number(String($0)) }
        object["code"] = code.map(DynamoDBStandInJSON.string)
        object["reason"] = reason.map(DynamoDBStandInJSON.string)
        object["status"] = status.map { .number(String($0)) }
        object["message"] = message.map(DynamoDBStandInJSON.string)
        object["ms"] = milliseconds.map { .number(String($0)) }
        return .object(object)
    }
}

/// The run's fault rules and their counts. The first rule that matches a request and acts on it decides what happens;
/// a rule that matches but doesn't act (still within `after`, past `count`, or not drawn) lets the next rule decide.
package final class DynamoDBStandInFaults: Sendable {
    private struct State {
        var rules: [DynamoDBStandInFaultRule] = []
        var seen: [String: Int] = [:]
        var acted: [String: Int] = [:]
        var generator: SeededGenerator
    }

    private let state: OSAllocatedUnfairLock<State>

    /// Rules with probabilities draw from a generator seeded with `seed` (a random seed when nil), so a run with the same
    /// seed and requests acts the same way.
    package init(seed: UInt64?) {
        state = OSAllocatedUnfairLock(initialState: State(generator: SeededGenerator(seed: seed ?? UInt64.random(in: 0...UInt64.max))))
    }

    /// The rules, in order.
    package var rules: [DynamoDBStandInFaultRule] { state.withLock { $0.rules } }

    /// Puts `rules` in place of the run's, with their counts from zero.
    package func replace(_ rules: [DynamoDBStandInFaultRule]) {
        state.withLock { state in
            state.rules = rules
            state.seen = [:]
            state.acted = [:]
        }
    }

    /// Puts `rules`, each narrowed to `scope`, in place of the rules within it, with their counts from zero; in place of
    /// the run's when the scope is everything.
    package func replace(_ rules: [DynamoDBStandInFaultRule], within scope: DynamoDBStandInScope) {
        guard !scope.isEverything else { return replace(rules) }
        let narrowed = rules.map(scope.narrowing)
        state.withLock { state in
            for rule in state.rules.filter(scope.owns) + narrowed {
                state.seen[rule.id] = nil
                state.acted[rule.id] = nil
            }
            state.rules = state.rules.filter { !scope.owns($0) } + narrowed
        }
    }

    /// The rules within `scope` as JSON, with how often each has matched and acted.
    package func json(within scope: DynamoDBStandInScope) -> DynamoDBStandInJSON {
        state.withLock { state in
            .array(state.rules.filter(scope.owns).map { $0.json(seen: state.seen[$0.id, default: 0], acted: state.acted[$0.id, default: 0]) })
        }
    }

    /// The rule that acts on a request, counting it for every rule it matches on the way; nil when none acts.
    package func decide(service: String, isStreams: Bool, operation: String, tables: [String], index: String?, region: String,
                        account: String) -> DynamoDBStandInFaultRule? {
        state.withLock { state in
            for rule in state.rules where rule.matches(service: service, isStreams: isStreams, operation: operation, tables: tables, index: index,
                                                       region: region, account: account) {
                let seen = state.seen[rule.id, default: 0] + 1
                state.seen[rule.id] = seen
                guard seen > rule.after else { continue }
                let acted = state.acted[rule.id, default: 0]
                if let count = rule.count, acted >= count { continue }
                if rule.probability < 1, Double(state.generator.next() >> 11) / Double(1 << 53) >= rule.probability { continue }
                state.acted[rule.id] = acted + 1
                return rule
            }
            return nil
        }
    }

    /// The rule that acts on `call`, if any.
    func decide(for call: DynamoDBStandInCall) -> DynamoDBStandInFaultRule? {
        let isStreams = call.prefix == DynamoDBStandInRouter.streamsPrefix
        let tables = call.service == "dynamodb" ? DynamoDBStandInCapacity.targets(of: call).map(\.table) : []
        return decide(service: call.service, isStreams: isStreams, operation: call.operation,
                      tables: tables.isEmpty ? DynamoDBStandInRewrite.table(in: call.body).map { [$0] } ?? [] : tables,
                      index: call.body["IndexName"]?.string, region: call.region, account: call.account)
    }

    /// The rules with their counts, for the control endpoint's `GET faults`.
    package var json: DynamoDBStandInJSON {
        state.withLock { state in
            .array(state.rules.map { $0.json(seen: state.seen[$0.id, default: 0], acted: state.acted[$0.id, default: 0]) })
        }
    }

    /// SplitMix64: small, fast, and the same numbers for the same seed on every Mac.
    private struct SeededGenerator: RandomNumberGenerator {
        var state: UInt64

        init(seed: UInt64) {
            state = seed
        }

        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }
}

// MARK: What a rule sends

extension DynamoDBStandInFaultRule {
    /// How long a stall lasts when the rule doesn't say: 10 minutes, past every client's patience.
    static let stallMilliseconds = 600_000

    /// The DynamoDB error a `throttle`, `error`, `expire` or `conflict` rule sends for `call`; nil for the other actions.
    func dynamoDBError(for call: DynamoDBStandInCall) -> DynamoDBStandInError? {
        switch action {
        case .throttle:
            let code = code ?? "ProvisionedThroughputExceededException"
            let target = DynamoDBStandInCapacity.targets(of: call).first
            let kind = DynamoDBStandInCapacity.kind(of: call)
            var reasons: [DynamoDBStandInJSON] = []
            if let target, let kind {
                let limit = switch code {
                case "RequestLimitExceeded": "AccountLimitExceeded"
                case "ThrottlingException": "MaxOnDemandThroughputExceeded"
                default: "ProvisionedThroughputExceeded"
                }
                reasons.append(DynamoDBStandInCapacity.throttlingReason(reason ?? target.resourceType + kind.rawValue + limit,
                                                                        resource: target.arn(prefix: call.arnPrefix)))
            } else if let reason, let table = DynamoDBStandInRewrite.table(in: call.body) {
                reasons.append(DynamoDBStandInCapacity.throttlingReason(reason, resource: call.arnPrefix + "table/" + table))
            }
            return DynamoDBStandInCapacity.throttle(code: code, reasons: reasons, message: message)
        case .error:
            let code = code ?? "InternalServerError"
            let status = status ?? (code == "InternalServerError" ? 500 : 400)
            let namespace = code.hasSuffix("ValidationException") ? DynamoDBStandInRules.validateNamespace : DynamoDBStandInRules.dynamoDBNamespace
            return DynamoDBStandInError(code: code, message: message ?? (code == "InternalServerError" ? "Internal server error" : nil), status: status,
                                        namespace: namespace, rule: DynamoDBStandInRules.faultError.id)
        case .expire:
            return DynamoDBStandInRules.expiredToken.error()
        case .conflict:
            guard ["TransactWriteItems", "TransactGetItems"].contains(call.operation) else {
                return DynamoDBStandInRules.faultConflict.error()
            }
            let count = max(call.body["TransactItems"]?.array?.count ?? 1, 1)
            let codes = ["TransactionConflict"] + Array(repeating: "None", count: count - 1)
            let reasons: [DynamoDBStandInJSON] = codes.map { code in
                code == "None" ? .object(["Code": "None"])
                    : .object(["Code": .string(code), "Message": .string(DynamoDBStandInRules.faultConflict.message())])
            }
            return DynamoDBStandInRules.faultCanceled.error(["codes": codes.joined(separator: ", ")], members: ["CancellationReasons": .array(reasons)])
        case .drop, .reset, .delay, .stall, .crc:
            return nil
        }
    }

    /// Another service's error for a `throttle`, `error` or `expire` rule: its code, words and status.
    var serviceError: (code: String, message: String, status: Int)? {
        switch action {
        case .throttle: (code ?? "ThrottlingException", message ?? "Rate exceeded", status ?? 400)
        case .error: (code ?? "InternalFailure", message ?? "Internal server error", status ?? (code == nil ? 500 : 400))
        case .expire: ("ExpiredTokenException", DynamoDBStandInRules.expiredToken.message(), 400)
        case .drop, .reset, .delay, .stall, .crc, .conflict: nil
        }
    }
}

extension DynamoDBStandInRules {
    /// The page on transactions and their conflicts.
    package static let transactionsPage = "https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/transaction-apis.html"
    /// The page on provisioned capacity and burst capacity.
    package static let burstPage = "https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/burst-adaptive-capacity.html"
    /// The page on on-demand tables' maximum throughput.
    package static let onDemandMaximumPage = "https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/on-demand-capacity-mode-max-throughput.html"

    /// Fault injection and capacity enforcement.
    package static let faultRules: [DynamoDBStandInRule] = [
        provisionedThroughputExceeded, requestLimitExceeded, throttling, faultError, faultConflict, faultCanceled, faultConnection, burstCapacity,
        onDemandMaximum,
    ]

    /// A provisioned table or index past its capacity.
    package static let provisionedThroughputExceeded = DynamoDBStandInRule(
        "throttle.provisioned", sources: [errorsPage],
        summary: "A throttled request on provisioned capacity gets ProvisionedThroughputExceededException with ThrottlingReasons, each "
            + "{reason: <Table|Index><Read|Write>ProvisionedThroughputExceeded, resource: <ARN>}; the page's words describe the error, and the "
            + "stand-in sends the words DynamoDB's replies are seen with.",
        code: "ProvisionedThroughputExceededException",
        message: "The level of configured provisioned throughput for the table was exceeded. Consider increasing your provisioning level with the "
            + "UpdateTable API.", runSheet: "q7")

    /// The account's throughput quota.
    package static let requestLimitExceeded = DynamoDBStandInRule(
        "throttle.request-limit", sources: [errorsPage],
        summary: "A request past the account's throughput quota gets RequestLimitExceeded with ThrottlingReasons "
            + "(<Table|Index><Read|Write>AccountLimitExceeded).",
        code: "RequestLimitExceeded",
        message: "Throughput exceeds the current throughput limit for your account. To request a limit increase, contact AWS Support at "
            + "https://aws.amazon.com/support.", isDocumentedText: true, runSheet: "q7")

    /// An on-demand table's maximum, a key range's limit, or control-plane calls too fast.
    package static let throttling = DynamoDBStandInRule(
        "throttle.throttling", sources: [errorsPage],
        summary: "A request past an on-demand table's or index's maximum throughput, or a key range's limit, gets ThrottlingException with "
            + "throttlingReasons (lower-case t), each <Table|Index><Read|Write><MaxOnDemandThroughputExceeded|KeyRangeThroughputExceeded>.",
        code: "ThrottlingException", message: "Rate of requests exceeds the allowed throughput.", isDocumentedText: true, runSheet: "q7")

    /// A fault rule's `error`.
    package static let faultError = DynamoDBStandInRule(
        "fault.error", sources: [errorsPage],
        summary: "A fault rule's error is sent as DynamoDB sends errors: its code in __type, its status (400, or 500 for InternalServerError) "
            + "and its words.", isDocumentedText: true)

    /// A single-item write against an item in a transaction.
    package static let faultConflict = DynamoDBStandInRule(
        "fault.conflict", sources: [transactionsPage],
        summary: "A PutItem, UpdateItem or DeleteItem on an item in an ongoing transaction gets TransactionConflictException; the words are "
            + "the stand-in's, as cancellation reasons carry them.",
        code: "TransactionConflictException", message: "Transaction is ongoing for the item", runSheet: "q22")

    /// A transaction with an item in another transaction.
    package static let faultCanceled = DynamoDBStandInRule(
        "fault.canceled", sources: [transactionsPage],
        summary: "A TransactWriteItems or TransactGetItems with an item in another transaction gets TransactionCanceledException with "
            + "CancellationReasons in the order of TransactItems, and the words list the reasons' codes.",
        code: "TransactionCanceledException", message: "Transaction cancelled, please refer cancellation reasons for specific reasons [{codes}]",
        runSheet: "q22")

    /// Broken replies a fault rule makes.
    package static let faultConnection = DynamoDBStandInRule(
        "fault.connection", sources: [errorsPage, lowLevelPage],
        summary: "A fault rule may drop the connection without a reply, reset it after the status line and headers, delay or stall the reply, or send an "
            + "x-amz-crc32 that doesn't match the body, so a client's retries and checks can be tried.", isDocumentedText: true)

    /// Provisioned capacity with burst.
    package static let burstCapacity = DynamoDBStandInRule(
        "capacity.burst", sources: [burstPage],
        summary: "With --enforce-capacity, each provisioned table and global secondary index keeps up to 300 seconds of unused read and write "
            + "capacity; a request is throttled when what's kept is used up, and what a request consumes comes off once it's answered. A new "
            + "table starts with one second's worth.", runSheet: "q7")

    /// On-demand maximum throughput.
    package static let onDemandMaximum = DynamoDBStandInRule(
        "capacity.on-demand-maximum", sources: [onDemandMaximumPage],
        summary: "With --enforce-capacity, an on-demand table or index with OnDemandThroughput maxima takes at most that many request units a "
            + "second, with no burst; past it, ThrottlingException with <Table|Index><Read|Write>MaxOnDemandThroughputExceeded.", runSheet: "q7")
}
