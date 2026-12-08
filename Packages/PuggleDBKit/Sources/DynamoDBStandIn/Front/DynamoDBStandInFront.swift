import AuroraStandIn
import Foundation
import os
import PuggleDBKit
import RedshiftStandIn

/// The local DynamoDB stand-in's front: what plays Amazon DynamoDB's edge for every request that reaches the stand-in.
///
/// DynamoDB local doesn't check request signatures, so the front checks them the way AWS does and then passes each
/// request on to DynamoDB local, signed again with a key made from the account ID, so each account's tables in each
/// region stay apart. On the way it:
/// 1. lets the `early` routes claim what signs its own way or not at all;
/// 2. refuses a request without a signature, or whose signature matches none of the endpoint's host names, in AWS's
///    shape (`DynamoDBStandInRequestCheck`);
/// 3. routes by the credential scope's service and X-Amz-Target: an owned operation, an operation nobody plays yet (a
///    gap), DynamoDB local, or another service;
/// 4. writes DynamoDB local's `ddblocal` ARNs in the request's region and account, both ways, and answers its errors
///    with `message` as AWS's page spells it;
/// 5. gives every reply a request ID in AWS's form, `x-amz-crc32` and DynamoDB's content type, and records an
///    `awsRequest` event.
///
/// `/_puggledb/<command>` with the run's token in `X-PuggleDB-Control` is the control endpoint (404 without it).
package final class DynamoDBStandInFront: Sendable {
    package let configuration: DynamoDBStandInConfiguration
    /// DynamoDB local.
    package let link: DynamoDBStandInLocalLink
    package let events: DynamoDBStandInEvents
    /// The run's Amazon S3 buckets and objects: what the embedded fake AWS serves, and where exports and imports go.
    package let objectStore: RedshiftStandInS3Store
    /// What a control request carries in `X-PuggleDB-Control`: 32 random hex digits.
    package let controlToken: String
    /// The sign-in services: AWS STS, IAM Identity Center, the identity providers and Amazon S3, and the temporary keys
    /// they give out.
    package let identity: DynamoDBStandInIdentity
    /// The run's fault rules.
    package let faults: DynamoDBStandInFaults
    private let check: DynamoDBStandInRequestCheck
    private let areaStates = OSAllocatedUnfairLock<[ObjectIdentifier: any DynamoDBStandInAreaState]>(initialState: [:])

    package init(configuration: DynamoDBStandInConfiguration, link: DynamoDBStandInLocalLink, events: DynamoDBStandInEvents,
                 objectStore: RedshiftStandInS3Store, identity: DynamoDBStandInIdentity) {
        self.configuration = configuration
        self.link = link
        self.events = events
        self.objectStore = objectStore
        self.identity = identity
        faults = DynamoDBStandInFaults(seed: configuration.seed)
        controlToken = (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
        check = DynamoDBStandInRequestCheck(configuration: configuration, temporaryKeys: { identity.temporaryKey($0) }) { keyID in
            configuration.account(withKey: keyID)?.id ?? identity.caller(ofKey: keyID)?.account
        }
    }

    /// The state `type`'s rule area keeps for the run, made the first time it's asked for.
    package func state<State: DynamoDBStandInAreaState>(_ type: State.Type) -> State {
        areaStates.withLock { states in
            if let state = states[ObjectIdentifier(type)] as? State { return state }
            let state = State()
            states[ObjectIdentifier(type)] = state
            return state
        }
    }

    // MARK: Answering

    /// Answers one request and records it.
    package func answer(_ request: StandInHTTPServer.Request) async -> StandInHTTPServer.Response {
        let started = ContinuousClock.now
        let date = Date()
        let requestID = DynamoDBStandInRewrite.requestID()
        let target = request.header("X-Amz-Target")
        if request.path.hasPrefix(Self.controlPrefix) {
            return await control(request)
        }
        for route in DynamoDBStandInRouter.early {
            if let routed = await route(self, request, requestID) {
                record(service: routed.service, action: routed.action, status: routed.response.status, host: request.header("Host"), region: nil,
                       account: nil, table: nil, since: started)
                return routed.response
            }
        }
        guard request.header("Authorization") != nil else {
            if request.method == "GET", request.path == "/", target == nil {
                return health(request)
            }
            let error = DynamoDBStandInRules.missingAuthentication.error()
            events.record(.refused(reason: error.code, message: error.message ?? "", host: request.header("Host")))
            let response = Self.response(error, requestID: requestID)
            record(service: "dynamodb", action: Self.operation(of: target), status: response.status, host: request.header("Host"), region: nil,
                   account: nil, table: nil, since: started)
            return response
        }
        let inspection = check.inspect(request, now: date)
        switch inspection.verdict {
        case .refused(let refusal, _):
            events.record(.refused(reason: refusal.code, message: refusal.message, host: request.header("Host")))
            let service = DynamoDBStandInRequestCheck.service(of: request) ?? ""
            let response: StandInHTTPServer.Response
            if service == "dynamodb" || target?.hasPrefix("DynamoDB") == true {
                response = Self.response(DynamoDBStandInRequestCheck.dynamoDBError(refusal), requestID: requestID)
            } else {
                response = Self.serviceError(code: refusal.code, message: refusal.message, status: refusal.status, target: target, requestID: requestID)
            }
            record(service: service, action: Self.action(of: request, operation: Self.operation(of: target)), status: response.status,
                   host: request.header("Host"), region: nil,
                   account: nil, table: nil, since: started)
            return response
        case .accepted(let service, let region, let signer):
            let host = inspection.host ?? request.header("Host") ?? ""
            let caller = caller(signedBy: signer)
            let (prefix, operation) = Self.split(target)
            let body = DynamoDBStandInJSON(data: request.body) ?? .object([:])
            let call = DynamoDBStandInCall(request: request, service: service, prefix: prefix, operation: operation, body: body, caller: caller,
                                           region: region, host: host, requestID: requestID, date: date, front: self)
            let response = await route(call, target: target)
            record(service: service, action: Self.action(of: request, operation: operation), status: response.status, host: host, region: region,
                   account: caller.account,
                   table: service == "dynamodb" ? DynamoDBStandInRewrite.table(in: body) : nil, since: started)
            return response
        }
    }

    /// Who signed with `signer`: an account's IAM user, or a role session.
    private func caller(signedBy signer: AWSCredentials) -> DynamoDBStandInCaller {
        if let account = configuration.account(withKey: signer.accessKeyID) {
            return DynamoDBStandInCaller.user(of: account)
        }
        // The check took the key, so it's a session's; one the stand-in can't place is taken as the first account's.
        return identity.caller(ofKey: signer.accessKeyID)
            ?? DynamoDBStandInCaller(account: configuration.account.id, accessKeyID: signer.accessKeyID, arn: configuration.account.userARN,
                                     userID: "", isTemporary: true)
    }

    /// A signed request's response from where it's routed, unless a fault rule acts on it: then the rule's error, a
    /// connection dropped or reset, a delay or stall first, or a damaged checksum after (`DynamoDBStandInFaultRule`).
    private func route(_ call: DynamoDBStandInCall, target: String?) async -> StandInHTTPServer.Response {
        let fault = faults.decide(for: call)
        if let fault {
            events.record(.fault(id: fault.id, action: fault.action.rawValue))
            switch fault.action {
            case .drop, .reset, .stall:
                if fault.action == .stall {
                    try? await Task.sleep(for: .milliseconds(fault.milliseconds ?? DynamoDBStandInFaultRule.stallMilliseconds))
                }
                var broken = StandInHTTPServer.Response(status: fault.action == .reset ? 200 : 0)
                broken.ending = fault.action == .reset ? .reset : .drop
                return broken
            case .delay:
                try? await Task.sleep(for: .milliseconds(fault.milliseconds ?? 1000))
            case .throttle, .error, .crc, .expire, .conflict:
                break
            }
        }
        var response = await route(call, target: target, fault: fault)
        if fault?.action == .crc, let index = response.headers.firstIndex(where: { $0.name.lowercased() == "x-amz-crc32" }) {
            response.headers[index].value = String((UInt32(response.headers[index].value) ?? 0) &+ 1)
        }
        return response
    }

    /// A signed request's response from where it's routed, or `fault`'s error.
    private func route(_ call: DynamoDBStandInCall, target: String?, fault: DynamoDBStandInFaultRule?) async -> StandInHTTPServer.Response {
        guard call.service == "dynamodb" else {
            if let error = fault?.serviceError {
                return Self.serviceError(code: error.code, message: error.message, status: error.status, target: target, requestID: call.requestID)
            }
            guard let handler = DynamoDBStandInRouter.services[call.service] else {
                events.record(.gap(what: call.service))
                let error = DynamoDBStandInRules.serviceGap.error(["service": call.service])
                return Self.serviceError(code: error.code, message: error.message ?? "", status: error.status, target: target, requestID: call.requestID)
            }
            return await handler(call)
        }
        var call = call
        let reply: DynamoDBStandInReply
        do throws(DynamoDBStandInError) {
            if let error = fault?.dynamoDBError(for: call) { throw error }
            reply = try await dynamoDBReply(&call, target: target)
        } catch {
            if error.rule == DynamoDBStandInRules.gapRule.id { events.record(.gap(what: error.message ?? call.target)) }
            reply = DynamoDBStandInReply(status: error.status, body: error.body)
        }
        for observer in Self.observers {
            await observer(call, reply.status, reply.observedBody ?? reply.body)
        }
        return Self.response(status: reply.status, body: reply.body, requestID: call.requestID)
    }

    /// The reply to a DynamoDB or DynamoDB Streams request: from its owned operation, the gap list, a request filter, or
    /// DynamoDB local. `call` is left as the filters changed it.
    private func dynamoDBReply(_ call: inout DynamoDBStandInCall, target: String?) async throws(DynamoDBStandInError) -> DynamoDBStandInReply {
        guard call.request.method == "POST" else { throw DynamoDBStandInRules.notPost.error() }
        guard target != nil else { throw DynamoDBStandInRules.missingTarget.error() }
        guard [DynamoDBStandInRouter.dynamoDBPrefix, DynamoDBStandInRouter.streamsPrefix].contains(call.prefix), !call.operation.isEmpty else {
            throw DynamoDBStandInRules.unknownOperation.error()
        }
        guard DynamoDBStandInJSON(data: call.request.body)?.object != nil else { throw DynamoDBStandInRules.serialization.error() }
        if let operation = DynamoDBStandInRouter.owned[call.target] {
            do {
                return try await operation(call)
            } catch let error as DynamoDBStandInError {
                throw error
            } catch {
                throw DynamoDBStandInRules.internalError.error(["reason": String(describing: error)])
            }
        }
        if let what = DynamoDBStandInRouter.gaps[call.target] {
            throw DynamoDBStandInRules.gap(what)
        }
        for filter in Self.requestFilters {
            let answered: DynamoDBStandInReply?
            do {
                answered = try await filter(&call)
            } catch let error as DynamoDBStandInError {
                throw error
            } catch {
                throw DynamoDBStandInRules.internalError.error(["reason": String(describing: error)])
            }
            if let answered { return answered }
        }
        return try await passThrough(call)
    }

    // MARK: DynamoDB local

    /// The request passed on to DynamoDB local for the caller's partition, its ARNs written in DynamoDB local's form,
    /// and the reply with them written back. DynamoDB local's errors are thrown with `message` as AWS spells it.
    ///
    /// An operation that reports capacity is sent with `ReturnConsumedCapacity: INDEXES`, so observers hear every
    /// table's and index's share (`observedBody`); the caller gets only what it asked for. A table description is run
    /// through the overlay's decorators.
    package func passThrough(_ call: DynamoDBStandInCall) async throws(DynamoDBStandInError) -> DynamoDBStandInReply {
        try refuseOtherResources(call)
        var sent = call.isBodyEdited ? call.body.data : call.request.body
        let asked = call.body["ReturnConsumedCapacity"]
        let forcesCapacity = Self.reportsCapacity.contains(call.target) && (asked == nil || asked?.string.map(Self.capacityValues.contains) == true)
        if forcesCapacity {
            sent = DynamoDBStandInJSONBytes.setting("ReturnConsumedCapacity", to: Data(#""INDEXES""#.utf8), in: sent)
        }
        let body = DynamoDBStandInRewrite.toLocal(sent, region: call.region, account: call.account)
        let reply: DynamoDBStandInLocalLink.Reply
        do {
            reply = try await link.send(target: call.target, body: body, account: call.account, region: call.region)
        } catch {
            throw DynamoDBStandInRules.localUnreachable.error(["reason": error.reason])
        }
        var rewritten = DynamoDBStandInRewrite.toCaller(reply.body, region: call.region, account: call.account)
        guard reply.status == 200 else {
            guard reply.status >= 500 else { throw Self.localError(status: reply.status, body: rewritten) }
            throw await localFailure(call, status: reply.status, body: rewritten)
        }
        if call.prefix == DynamoDBStandInRouter.dynamoDBPrefix {
            rewritten = DynamoDBStandInTableStatus.record(call, reply: rewritten)
            rewritten = await DynamoDBStandInOverlay.decorate(rewritten, operation: call.operation, account: call.account, region: call.region,
                                                              front: self)
        } else if call.operation == "GetRecords" {
            rewritten = Self.streamRecords(rewritten)
        }
        guard forcesCapacity else { return DynamoDBStandInReply(status: 200, body: rewritten) }
        return DynamoDBStandInReply(status: 200, body: Self.capacity(rewritten, asked: asked?.string ?? "NONE"), observedBody: rewritten)
    }

    /// The operations that take ReturnConsumedCapacity.
    static let reportsCapacity: Set<String> = Set(["GetItem", "PutItem", "UpdateItem", "DeleteItem", "Query", "Scan", "BatchGetItem", "BatchWriteItem",
                                                   "TransactGetItems", "TransactWriteItems", "ExecuteStatement", "BatchExecuteStatement",
                                                   "ExecuteTransaction"].map { DynamoDBStandInRouter.dynamoDBPrefix + "." + $0 })
    /// ReturnConsumedCapacity's values: anything else is passed on as sent, for DynamoDB local to refuse.
    static let capacityValues: Set<String> = ["INDEXES", "TOTAL", "NONE"]

    /// A reply with the ConsumedCapacity DynamoDB local gave for INDEXES cut to what `asked` asks for: all of it for
    /// INDEXES, without the per-table and per-index detail for TOTAL, and none for NONE. Edited on the bytes, so the
    /// items stay as DynamoDB local wrote them.
    static func capacity(_ body: Data, asked: String) -> Data {
        switch asked {
        case "INDEXES":
            return body
        case "TOTAL":
            guard let value = DynamoDBStandInJSONBytes.value(of: "ConsumedCapacity", in: body) else { return body }
            let total = DynamoDBStandInJSONBytes.removing(members: ["Table", "LocalSecondaryIndexes", "GlobalSecondaryIndexes"], fromEach: value)
            return DynamoDBStandInJSONBytes.setting("ConsumedCapacity", to: total, in: body)
        default:
            return DynamoDBStandInJSONBytes.removing("ConsumedCapacity", from: body)
        }
    }

    /// Sends `operation` with `body` to DynamoDB local for `account` in `region` (ARNs in the caller's form, both ways)
    /// and returns the reply's JSON: for rule areas that need DynamoDB local's data (a backup's items, a replica's
    /// table). Throws DynamoDB local's error, or `localUnreachable`.
    package func local(_ operation: String, _ body: DynamoDBStandInJSON, account: String, region: String,
                       prefix: String = DynamoDBStandInRouter.dynamoDBPrefix) async throws(DynamoDBStandInError) -> DynamoDBStandInJSON {
        let sent = DynamoDBStandInRewrite.toLocal(body.data, region: region, account: account)
        let reply: DynamoDBStandInLocalLink.Reply
        do {
            reply = try await link.send(target: prefix + "." + operation, body: sent, account: account, region: region)
        } catch {
            throw DynamoDBStandInRules.localUnreachable.error(["reason": error.reason])
        }
        let rewritten = DynamoDBStandInRewrite.toCaller(reply.body, region: region, account: account)
        guard reply.status == 200 else { throw Self.localError(status: reply.status, body: rewritten) }
        return DynamoDBStandInJSON(data: rewritten) ?? .object([:])
    }

    /// DynamoDB local's own failure (a 500 InternalFailure, for requests AWS refuses as the client's fault or plays
    /// differently) as AWS answers it: a missing PartiQL statement or a sequence number that isn't the shard's is a
    /// ValidationException, a table whose name differs only in case from another's is a gap (DynamoDB local's names
    /// ignore case), and anything else is DynamoDB's InternalServerError. The event `localFailure` keeps DynamoDB
    /// local's words.
    private func localFailure(_ call: DynamoDBStandInCall, status: Int, body: Data) async -> DynamoDBStandInError {
        let failure = Self.localError(status: status, body: body)
        events.record(.localFailure(operation: call.operation, status: status, message: failure.message ?? ""))
        switch call.operation {
        case "ExecuteStatement" where call.body["Statement"] == nil:
            return DynamoDBStandInRules.statementMissing.error()
        case "GetShardIterator" where call.body["SequenceNumber"] != nil:
            return DynamoDBStandInRules.sequenceNumberUnknown.error()
        case "CreateTable":
            if let name = call.body["TableName"]?.string, await hasTable(differingInCaseFrom: DynamoDBStandInRewrite.ARN(name)?.table ?? name, call: call) {
                return DynamoDBStandInRules.gap(DynamoDBStandInRules.caseOnlyNames)
            }
        case "Query", "Scan":
            // DynamoDB local answers 500 while it's still building a new global secondary index (3.3.2, observed).
            if let index = call.body["IndexName"]?.string, let table = DynamoDBStandInRewrite.table(in: call.body),
               let described = try? await local("DescribeTable", ["TableName": .string(table)], account: call.account, region: call.region),
               let status = described["Table"]?["GlobalSecondaryIndexes"]?.array?.first(where: { $0["IndexName"]?.string == index })?["IndexStatus"]?.string,
               status == DynamoDBStandInRegistry.creating {
                return DynamoDBStandInRules.indexNotActive.error(["index": index])
            }
        default:
            break
        }
        return DynamoDBStandInRules.localFailure.error()
    }

    /// Whether the caller's account has a table in the region whose name is `name` in other letter cases.
    private func hasTable(differingInCaseFrom name: String, call: DynamoDBStandInCall) async -> Bool {
        var start: DynamoDBStandInJSON?
        repeat {
            var body: [String: DynamoDBStandInJSON] = [:]
            body["ExclusiveStartTableName"] = start
            guard let page = try? await local("ListTables", .object(body), account: call.account, region: call.region) else { return false }
            if page["TableNames"]?.array?.contains(where: { $0.string.map { $0 != name && $0.lowercased() == name.lowercased() } == true }) == true {
                return true
            }
            start = page["LastEvaluatedTableName"]
        } while start != nil
        return false
    }

    /// GetRecords' reply with each record of an item that Time to Live deleted as AWS writes it: `REMOVE`, with the
    /// service as `userIdentity` (DynamoDB local writes `UNKNOWN_TO_SDK_VERSION` and no `userIdentity`). Edited on the
    /// bytes, so the items' images stay as DynamoDB local wrote them.
    static func streamRecords(_ body: Data) -> Data {
        guard let records = DynamoDBStandInJSONBytes.value(of: "Records", in: body), let elements = DynamoDBStandInJSONBytes.elements(records) else {
            return body
        }
        let unknown = Data(#""UNKNOWN_TO_SDK_VERSION""#.utf8)
        guard elements.contains(where: { DynamoDBStandInJSONBytes.value(of: "eventName", in: $0) == unknown }) else { return body }
        let fixed = elements.map { record -> Data in
            guard DynamoDBStandInJSONBytes.value(of: "eventName", in: record) == unknown else { return record }
            let removed = DynamoDBStandInJSONBytes.setting("eventName", to: Data(#""REMOVE""#.utf8), in: record)
            return DynamoDBStandInJSONBytes.setting("userIdentity", to: Data(DynamoDBStandInRules.ttlUserIdentity.utf8), in: removed)
        }
        var array = Data("[".utf8)
        for (position, record) in fixed.enumerated() {
            if position > 0 { array.append(UInt8(ascii: ",")) }
            array.append(record)
        }
        array.append(UInt8(ascii: "]"))
        return DynamoDBStandInJSONBytes.setting("Records", to: array, in: body)
    }

    /// Refuses a request that names a table or stream of another account or region by its ARN: DynamoDB local would
    /// take it as the caller's own table of that name.
    package func refuseOtherResources(_ call: DynamoDBStandInCall) throws(DynamoDBStandInError) {
        let partition = DynamoDBStandInHosts.partition(ofRegion: call.region)
        for arn in DynamoDBStandInRewrite.namedARNs(in: call.body) {
            if arn.account != call.account {
                throw DynamoDBStandInRules.otherAccountResource.error(["caller": call.caller.arn, "operation": call.operation, "resource": arn.text])
            }
            if arn.region != call.region || arn.partition != partition {
                throw DynamoDBStandInRules.otherRegionResource.error(["resource": arn.text])
            }
        }
    }

    /// DynamoDB local's error as the caller gets it: its `__type` split into namespace and code, its `Message` (or
    /// `message`) as `message`, and its other members (`Item`, `CancellationReasons`) kept.
    static func localError(status: Int, body: Data) -> DynamoDBStandInError {
        var members = DynamoDBStandInJSON(data: body)?.object ?? [:]
        let type = members.removeValue(forKey: "__type")?.string ?? "InternalFailure"
        let message = members.removeValue(forKey: "Message")?.string ?? members.removeValue(forKey: "message")?.string
        let hash = type.lastIndex(of: "#")
        let namespace = hash.map { String(type[..<$0]) } ?? DynamoDBStandInRules.dynamoDBNamespace
        let code = hash.map { String(type[type.index(after: $0)...]) } ?? type
        return DynamoDBStandInError(code: code, message: message, status: status, namespace: namespace, members: members)
    }

    // MARK: Replies

    /// A DynamoDB reply: `status` and `body` with AWS's headers.
    static func response(status: Int, body: Data, requestID: String) -> StandInHTTPServer.Response {
        StandInHTTPServer.Response(status: status, headers: [("x-amzn-RequestId", requestID), ("x-amz-crc32", DynamoDBStandInRewrite.crc32(body)),
                                                             ("Content-Type", "application/x-amz-json-1.0")], body: body)
    }

    /// A DynamoDB error reply.
    static func response(_ error: DynamoDBStandInError, requestID: String) -> StandInHTTPServer.Response {
        response(status: error.status, body: error.body, requestID: requestID)
    }

    /// Another service's error: JSON (1.0 for CloudWatch's, 1.1 for the others) when the request named an X-Amz-Target,
    /// else the Query protocol's XML.
    static func serviceError(code: String, message: String, status: Int, target: String?, requestID: String) -> StandInHTTPServer.Response {
        if let target {
            let version = target.hasPrefix("GraniteServiceVersion") || target.hasPrefix("DynamoDB") ? "1.0" : "1.1"
            let body = DynamoDBStandInJSON.object(["__type": .string(code), "message": .string(message)]).data
            return StandInHTTPServer.Response(status: status, headers: [("x-amzn-RequestId", requestID), ("Content-Type", "application/x-amz-json-" + version)],
                                              body: body)
        }
        func escaped(_ text: String) -> String {
            text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
        }
        let xml = "<ErrorResponse><Error><Type>Sender</Type><Code>\(escaped(code))</Code><Message>\(escaped(message))</Message></Error>"
            + "<RequestId>\(requestID)</RequestId></ErrorResponse>"
        return StandInHTTPServer.Response(status: status, headers: [("x-amzn-RequestId", requestID), ("Content-Type", "text/xml")], body: Data(xml.utf8))
    }

    /// An unsigned `GET /`: "healthy: <host> " as plain text.
    private func health(_ request: StandInHTTPServer.Request) -> StandInHTTPServer.Response {
        let sent = request.header("Host") ?? ""
        let host = sent.isEmpty || DynamoDBStandInHosts.isLoopback(sent)
            ? DynamoDBStandInHosts.dynamoDBHosts(region: configuration.region, account: nil, endpointHosts: [])[0] : sent
        return StandInHTTPServer.Response(status: 200, headers: [("Content-Type", "text/plain")],
                                          body: Data(DynamoDBStandInRules.health.message(["host": host]).utf8))
    }

    /// Records the `awsRequest` event.
    private func record(service: String, action: String, status: Int, host: String?, region: String?, account: String?, table: String?,
                        since started: ContinuousClock.Instant) {
        let elapsed = ContinuousClock.now - started
        let milliseconds = Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
        events.record(.awsRequest(service: service, action: action, status: status, host: host, hostKind: host.map { DynamoDBStandInHosts.kind(of: $0).rawValue },
                                  region: region, account: account, table: table, milliseconds: milliseconds))
    }

    /// The action a request names, for its `awsRequest` event: its X-Amz-Target's `operation`, or for the Query
    /// protocol (AWS STS, CloudWatch's Query form), which has none, the Action of its form or its URL's query.
    static func action(of request: StandInHTTPServer.Request, operation: String) -> String {
        guard operation.isEmpty else { return operation }
        return request.form.first { $0.name == "Action" }?.value ?? request.query.first { $0.name == "Action" }?.value ?? ""
    }

    /// An X-Amz-Target's prefix and operation: ("DynamoDB_20120810", "PutItem"); ("", "") without one.
    static func split(_ target: String?) -> (prefix: String, operation: String) {
        guard let target else { return ("", "") }
        guard let dot = target.lastIndex(of: ".") else { return ("", target) }
        return (String(target[..<dot]), String(target[target.index(after: dot)...]))
    }

    /// An X-Amz-Target's operation; "" without one.
    static func operation(of target: String?) -> String {
        split(target).operation
    }
}

// MARK: Hooks and the control endpoint

extension DynamoDBStandInFront {
    /// Run in order on a DynamoDB request about to go to DynamoDB local: one line per rule area.
    package static let requestFilters: [DynamoDBStandInRequestFilter] = [
        DynamoDBStandInResourcePolicies.filter,
        DynamoDBStandInTableStatus.filter,
        DynamoDBStandInCapacity.filter,
        DynamoDBStandInPointInTime.beforeWrite,
        DynamoDBStandInReplication.beforeRequest,
        DynamoDBStandInTableSettings.filter,
    ]
    /// Hear every DynamoDB and DynamoDB Streams request once it's answered: one line per rule area.
    package static let observers: [DynamoDBStandInObserver] = [
        DynamoDBStandInCapacity.observe,
        DynamoDBStandInPointInTime.afterWrite,
        DynamoDBStandInReplication.afterRequest,
        DynamoDBStandInTableSettings.observe,
        DynamoDBStandInResourcePolicies.observe,
    ]
    /// Move timed changes on to now, for `POST /_puggledb/settle` and SIGUSR1: one line per rule area.
    package static let settlers: [DynamoDBStandInSettler] = [
        DynamoDBStandInTableStatus.settle,
        DynamoDBStandInProtection.settle,
        DynamoDBStandInReplication.settle,
        DynamoDBStandInTableSettings.settle,
        DynamoDBStandInResourcePolicies.settle,
    ]
    /// More commands of the control endpoint, keyed by method and name ("POST replicate"): one line per rule area.
    package static let controls: [String: DynamoDBStandInControl] = DynamoDBStandInReplication.controls

    /// Where the control endpoint's paths start.
    package static let controlPrefix = "/_puggledb/"

    /// Runs every settler, so each timed change of the tables `scope` names (every table's by default) has happened.
    package func settle(_ scope: DynamoDBStandInScope = .everything) async {
        for settler in Self.settlers {
            await settler(self, scope)
        }
    }

    /// A control request: 404, as for any path the endpoint doesn't have, unless it carries the run's token; then the
    /// front's own commands or a rule area's. The front's own: `POST settle` (every timed change happens now),
    /// `POST expire` (every temporary key, token and assertion given out so far expires), `GET state` (each table the
    /// registry knows, with its ID, status and counts), `GET events?after=N` (the events recorded after the Nth),
    /// `POST refresh-counts` (every table's counts are taken afresh at its next description), `POST faults` (the body's
    /// fault rules replace the run's; 400 with a sentence when they can't be read), `DELETE faults` (no more rules) and
    /// `GET faults` (the rules, with how often each matched and acted). Each of them but `GET state` and `GET events`
    /// acts only on what the URL's scope names, when it names something (`?table=Music&account=123456789012`,
    /// `DynamoDBStandInScope`), and the reply says which.
    private func control(_ request: StandInHTTPServer.Request) async -> StandInHTTPServer.Response {
        let notFound = StandInHTTPServer.Response(status: 404, headers: [("Content-Type", "text/plain")], body: Data("Not Found\n".utf8))
        guard let token = request.header("X-PuggleDB-Control"), Self.sameBytes(Array(token.utf8), Array(controlToken.utf8)) else {
            return notFound
        }
        let name = String(request.path.dropFirst(Self.controlPrefix.count))
        let key = request.method + " " + name
        let scope = DynamoDBStandInScope(request: request)
        events.record(.control(command: key))
        if key == "POST settle" {
            await settle(scope)
            return Self.controlReply(["settled": .bool(true), "scope": scope.json])
        }
        if key == "POST expire" {
            identity.expire(scope)
            return Self.controlReply(["expired": .bool(true), "scope": scope.json])
        }
        if key == "GET state" {
            return Self.controlReply(["tables": registry.state(at: registry.now)])
        }
        if key == "GET events" {
            return eventsReply(request)
        }
        if key == "POST refresh-counts" {
            registry.refreshCounts(scope)
            return Self.controlReply(["refreshed": .bool(true), "scope": scope.json])
        }
        if key == "POST faults" {
            do throws(DynamoDBStandInFaultRule.ReadError) {
                let rules = try DynamoDBStandInFaultRule.rules(from: request.body)
                faults.replace(rules, within: scope)
                return Self.controlReply(["rules": .number(String(rules.count)), "scope": scope.json])
            } catch {
                return Self.controlReply(["message": .string(error.description)], status: 400)
            }
        }
        if key == "DELETE faults" {
            faults.replace([], within: scope)
            return Self.controlReply(["rules": .number("0"), "scope": scope.json])
        }
        if key == "GET faults" {
            return Self.controlReply(["rules": faults.json(within: scope), "scope": scope.json])
        }
        guard let command = Self.controls[key] else { return notFound }
        return await command(self, request)
    }

    /// `GET events?after=N`: the events numbered after N (all those kept without it), each as its JSON line's object with
    /// its number as `n`, and `last`, the last number given so far. It reads and changes nothing, so it takes no scope.
    private func eventsReply(_ request: StandInHTTPServer.Request) -> StandInHTTPServer.Response {
        let after = request.query.last { $0.name == "after" }.flatMap { Int($0.value) } ?? 0
        let (found, last) = events.recorded(after: after)
        let lines: [DynamoDBStandInJSON] = found.compactMap { number, event in
            guard var object = DynamoDBStandInJSON(data: Data(event.jsonLine.utf8))?.object else { return nil }
            object["n"] = .number(String(number))
            return .object(object)
        }
        return Self.controlReply(["events": .array(lines), "last": .number(String(last))])
    }

    /// Whether two byte strings are the same, compared in a time that doesn't depend on where they differ.
    private static func sameBytes(_ lhs: [UInt8], _ rhs: [UInt8]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        return zip(lhs, rhs).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    /// A control command's JSON reply.
    package static func controlReply(_ members: [String: DynamoDBStandInJSON], status: Int = 200) -> StandInHTTPServer.Response {
        StandInHTTPServer.Response(status: status, headers: [("Content-Type", "application/json")], body: DynamoDBStandInJSON.object(members).data)
    }
}

extension DynamoDBStandInRewrite.ARN {
    /// The ARN as text.
    package var text: String { "arn:\(partition):dynamodb:\(region):\(account):\(resource)" }
}
