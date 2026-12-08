import Foundation

/// Kinesis Data Streams destinations of DynamoDB tables: EnableKinesisStreamingDestination,
/// DisableKinesisStreamingDestination, UpdateKinesisStreamingDestination and DescribeKinesisStreamingDestination,
/// which DynamoDB local lacks, and the change records an ACTIVE destination writes to the fake Kinesis.
///
/// A destination is ENABLING for a second, then ACTIVE; DISABLING for a second, then DISABLED (and kept, as AWS lists
/// it); an update of the timestamp precision is UPDATING for a second, and the new precision applies once it's ACTIVE
/// again. A table streams to one Kinesis data stream in its own account and region at a time.
///
/// While a destination is ACTIVE or UPDATING, the request filter reads the old image of each item a PutItem,
/// UpdateItem, DeleteItem, BatchWriteItem or TransactWriteItems is about to change, and the observer reads the new one
/// once DynamoDB local has answered, and writes an INSERT, MODIFY or REMOVE record to the stream. PartiQL writes and
/// Time to Live deletes are found by reading the table whole (`DynamoDBStandInKinesisSweeps.swift`).
package enum DynamoDBStandInKinesisDestinations {
    /// How long ENABLING, UPDATING and DISABLING last.
    static let seconds: Double = 1
    /// The writes whose changes are captured.
    static let writes: Set<String> = ["PutItem", "UpdateItem", "DeleteItem", "BatchWriteItem", "TransactWriteItems"]
    /// The precisions of ApproximateCreationDateTime.
    static let precisions: Set<String> = ["MILLISECOND", "MICROSECOND"]

    /// One destination of a table.
    package struct Destination: Sendable {
        package var streamARN: String
        package var status: String
        package var until: Date
        package var precision: String
        /// The precision an update sets once it's done.
        package var pending: String?

        /// Whether changes go to the stream: ACTIVE, or UPDATING its precision.
        var isStreaming: Bool { status == "ACTIVE" || status == "UPDATING" }

        var json: DynamoDBStandInJSON {
            ["StreamArn": .string(streamARN), "DestinationStatus": .string(status), "ApproximateCreationDateTimePrecision": .string(precision)]
        }
    }

    /// An item a write is about to change: its table, key and image before.
    package struct Capture: Sendable {
        package var table: DynamoDBStandInProtection.TableKey
        package var key: DynamoDBStandInJSON
        package var old: DynamoDBStandInJSON?
    }

    /// The operations, by X-Amz-Target.
    static let operations: [String: DynamoDBStandInOperation] = [
        DynamoDBStandInRouter.dynamoDBPrefix + ".EnableKinesisStreamingDestination": { call in try await enable(call) },
        DynamoDBStandInRouter.dynamoDBPrefix + ".DisableKinesisStreamingDestination": { call in try await disable(call) },
        DynamoDBStandInRouter.dynamoDBPrefix + ".UpdateKinesisStreamingDestination": { call in try await update(call) },
        DynamoDBStandInRouter.dynamoDBPrefix + ".DescribeKinesisStreamingDestination": { call in try await describe(call) },
    ]

    // MARK: Operations

    /// The table a request names, which must be there.
    static func table(_ call: DynamoDBStandInCall) async throws(DynamoDBStandInError) -> DynamoDBStandInProtection.TableKey {
        let text = try DynamoDBStandInProtection.required("TableName", in: call.body, as: "tableName")
        let key = try DynamoDBStandInProtection.table(text, call: call)
        _ = try await DynamoDBStandInProtection.describe(key, front: call.front)
        return key
    }

    /// The stream a request names, which must be a Kinesis stream of the table's account and region that's there.
    static func stream(_ call: DynamoDBStandInCall, table: DynamoDBStandInProtection.TableKey) throws(DynamoDBStandInError) -> String {
        let arn = try DynamoDBStandInProtection.required("StreamArn", in: call.body, as: "streamArn")
        guard arn.count >= 37, let key = DynamoDBStandInKinesis.Key(arn: arn) else {
            throw validation.error(["reason": "StreamArn \(arn) isn't a Kinesis data stream's ARN."])
        }
        guard key.account == table.account, key.region == table.region else {
            throw validation.error(["reason": "A table streams only to a Kinesis data stream in its own account and Region, not to \(arn)."])
        }
        guard DynamoDBStandInKinesis.exists(key, front: call.front) else { throw streamNotFound.error(["stream": arn]) }
        return arn
    }

    /// A precision a configuration gives, MILLISECOND unless it gives one.
    static func readPrecision(_ configuration: DynamoDBStandInJSON?, member: String) throws(DynamoDBStandInError) -> String? {
        guard let value = configuration?["ApproximateCreationDateTimePrecision"] else { return nil }
        guard let text = value.string, precisions.contains(text) else {
            throw validation.error(["reason": "\(member).ApproximateCreationDateTimePrecision is MILLISECOND or MICROSECOND, not \(value.string ?? value.text)."])
        }
        return text
    }

    /// The table's destinations, each moved on to now.
    static func destinations(of key: DynamoDBStandInProtection.TableKey, front: DynamoDBStandInFront) -> [Destination] {
        advance(key, front: front)
        return front.replication.withStorage { $0.destinations[key] ?? [] }
    }

    /// EnableKinesisStreamingDestination [kin-en].
    static func enable(_ call: DynamoDBStandInCall) async throws -> DynamoDBStandInReply {
        let key = try await table(call)
        let arn = try stream(call, table: key)
        let precision = try readPrecision(call.body["EnableKinesisStreamingConfiguration"], member: "EnableKinesisStreamingConfiguration") ?? "MILLISECOND"
        if let busy = destinations(of: key, front: call.front).first(where: { $0.status != "DISABLED" && $0.status != "ENABLE_FAILED" }) {
            throw oneStream.error(["table": key.table, "stream": busy.streamARN, "status": busy.status])
        }
        let until = call.front.replication.now.addingTimeInterval(seconds)
        call.front.replication.withStorage { storage in
            var list = storage.destinations[key] ?? []
            list.removeAll { $0.streamARN == arn }
            list.append(Destination(streamARN: arn, status: "ENABLING", until: until, precision: precision))
            storage.destinations[key] = list
        }
        return .json(["TableName": .string(key.table), "StreamArn": .string(arn), "DestinationStatus": "ENABLING",
                      "EnableKinesisStreamingConfiguration": ["ApproximateCreationDateTimePrecision": .string(precision)]])
    }

    /// DisableKinesisStreamingDestination [kin-dis].
    static func disable(_ call: DynamoDBStandInCall) async throws -> DynamoDBStandInReply {
        let key = try await table(call)
        let arn = try DynamoDBStandInProtection.required("StreamArn", in: call.body, as: "streamArn")
        guard let current = destinations(of: key, front: call.front).first(where: { $0.streamARN == arn }), current.status == "ACTIVE" else {
            throw notStreaming.error(["table": key.table, "stream": arn])
        }
        let until = call.front.replication.now.addingTimeInterval(seconds)
        change(key, arn: arn, front: call.front) { destination in
            destination.status = "DISABLING"
            destination.until = until
        }
        var reply: [String: DynamoDBStandInJSON] = ["TableName": .string(key.table), "StreamArn": .string(arn), "DestinationStatus": "DISABLING"]
        reply["EnableKinesisStreamingConfiguration"] = ["ApproximateCreationDateTimePrecision": .string(current.precision)]
        return .json(.object(reply))
    }

    /// UpdateKinesisStreamingDestination: a new timestamp precision, from when the update is done [kin-up].
    static func update(_ call: DynamoDBStandInCall) async throws -> DynamoDBStandInReply {
        let key = try await table(call)
        let arn = try DynamoDBStandInProtection.required("StreamArn", in: call.body, as: "streamArn")
        let configuration = call.body["UpdateKinesisStreamingConfiguration"]
        guard let precision = try readPrecision(configuration, member: "UpdateKinesisStreamingConfiguration") else {
            throw validation.error(["reason": "UpdateKinesisStreamingConfiguration needs ApproximateCreationDateTimePrecision."])
        }
        guard let current = destinations(of: key, front: call.front).first(where: { $0.streamARN == arn }), current.status == "ACTIVE" else {
            throw notStreaming.error(["table": key.table, "stream": arn])
        }
        let until = call.front.replication.now.addingTimeInterval(seconds)
        change(key, arn: arn, front: call.front) { destination in
            destination.status = "UPDATING"
            destination.until = until
            destination.pending = precision
        }
        return .json(["TableName": .string(key.table), "StreamArn": .string(arn), "DestinationStatus": "UPDATING",
                      "UpdateKinesisStreamingConfiguration": ["ApproximateCreationDateTimePrecision": .string(precision)]])
    }

    /// DescribeKinesisStreamingDestination: every destination the table has had, in the order they were added [kin-de].
    static func describe(_ call: DynamoDBStandInCall) async throws -> DynamoDBStandInReply {
        let key = try await table(call)
        return .json(["TableName": .string(key.table), "KinesisDataStreamDestinations": .array(destinations(of: key, front: call.front).map(\.json))])
    }

    /// Changes the destination of `key` that streams to `arn`.
    static func change(_ key: DynamoDBStandInProtection.TableKey, arn: String, front: DynamoDBStandInFront,
                       _ body: @escaping @Sendable (inout Destination) -> Void) {
        front.replication.withStorage { storage in
            guard var list = storage.destinations[key], let index = list.firstIndex(where: { $0.streamARN == arn }) else { return }
            body(&list[index])
            storage.destinations[key] = list
        }
    }

    // MARK: Statuses

    /// Moves `key`'s destinations on to now: ENABLING and UPDATING ones that are due are ACTIVE (an update's precision
    /// with it), DISABLING ones DISABLED.
    static func advance(_ key: DynamoDBStandInProtection.TableKey, front: DynamoDBStandInFront) {
        let now = front.replication.now
        front.replication.withStorage { storage in
            guard var list = storage.destinations[key] else { return }
            for index in list.indices where list[index].until <= now {
                switch list[index].status {
                case "ENABLING", "UPDATING":
                    list[index].status = "ACTIVE"
                    if let pending = list[index].pending { list[index].precision = pending }
                    list[index].pending = nil
                case "DISABLING":
                    list[index].status = "DISABLED"
                default:
                    break
                }
            }
            storage.destinations[key] = list
        }
    }

    /// The settler's part: every change of the destinations of the tables `scope` names ends now.
    static func settle(_ front: DynamoDBStandInFront, scope: DynamoDBStandInScope = .everything) {
        let now = front.replication.now
        let keys = front.replication.withStorage { storage in
            for (key, list) in storage.destinations where scope.contains(account: key.account, table: key.table) {
                storage.destinations[key] = list.map { destination in
                    var settled = destination
                    settled.until = min(settled.until, now)
                    return settled
                }
            }
            return storage.destinations.keys.filter { scope.contains(account: $0.account, table: $0.table) }
        }
        for key in keys {
            advance(key, front: front)
        }
    }

    // MARK: Change records

    /// The request filter's part: before a write to a table that streams to Kinesis, the image of each item it changes.
    static func capture(_ call: DynamoDBStandInCall) async {
        guard call.prefix == DynamoDBStandInRouter.dynamoDBPrefix else { return }
        if partiQLWrites.contains(call.operation) {
            await capturePartiQL(call)
            return
        }
        guard writes.contains(call.operation) else { return }
        let front = call.front
        var captures: [Capture] = []
        var keyNames: [String: [String]] = [:]
        for (name, items) in touched(call.body, operation: call.operation) {
            let table = DynamoDBStandInProtection.TableKey(account: call.account, region: call.region, table: DynamoDBStandInRewrite.ARN(name)?.table ?? name)
            guard destinations(of: table, front: front).contains(where: \.isStreaming) else { continue }
            if keyNames[table.table] == nil {
                let described = try? await front.local("DescribeTable", ["TableName": .string(table.table)], account: table.account, region: table.region)
                keyNames[table.table] = DynamoDBStandInTableSnapshot.keyNames(of: described?["Table"] ?? [:])
            }
            let names = keyNames[table.table] ?? []
            guard !names.isEmpty else { continue }
            for item in items {
                var key: [String: DynamoDBStandInJSON] = [:]
                for name in names { key[name] = item[name] }
                guard key.count == names.count else { continue }
                let old = try? await front.local("GetItem", ["TableName": .string(table.table), "Key": .object(key), "ConsistentRead": true],
                                                 account: table.account, region: table.region)
                captures.append(Capture(table: table, key: .object(key), old: old?["Item"]))
            }
        }
        guard !captures.isEmpty else { return }
        let found = captures
        front.replication.withStorage { storage in
            if storage.captures.count >= 1000 { storage.captures = [:] }
            storage.captures[call.requestID] = found
        }
    }

    /// The tables a write changes, each with the items or keys it names.
    static func touched(_ body: DynamoDBStandInJSON, operation: String) -> [(table: String, items: [DynamoDBStandInJSON])] {
        switch operation {
        case "PutItem":
            guard let table = body["TableName"]?.string, let item = body["Item"] else { return [] }
            return [(table, [item])]
        case "UpdateItem", "DeleteItem":
            guard let table = body["TableName"]?.string, let key = body["Key"] else { return [] }
            return [(table, [key])]
        case "BatchWriteItem":
            return (body["RequestItems"]?.object ?? [:]).sorted { $0.key < $1.key }.map { table, writes in
                (table, (writes.array ?? []).compactMap { $0["PutRequest"]?["Item"] ?? $0["DeleteRequest"]?["Key"] })
            }
        default:
            var tables: [String: [DynamoDBStandInJSON]] = [:]
            var order: [String] = []
            for action in body["TransactItems"]?.array ?? [] {
                for (kind, member) in action.object ?? [:] where kind != "ConditionCheck" {
                    guard let table = member["TableName"]?.string, let item = member["Item"] ?? member["Key"] else { continue }
                    if tables[table] == nil { order.append(table) }
                    tables[table, default: []].append(item)
                }
            }
            return order.map { ($0, tables[$0] ?? []) }
        }
    }

    /// The observer's part: once a write is answered, a record of each item it changed goes to the table's stream; a
    /// deleted table's destinations go with it.
    static func emit(_ call: DynamoDBStandInCall, status: Int) async {
        guard call.prefix == DynamoDBStandInRouter.dynamoDBPrefix else { return }
        let front = call.front
        if call.operation == "DeleteTable", status == 200, let name = call.body["TableName"]?.string {
            let key = DynamoDBStandInProtection.TableKey(account: call.account, region: call.region, table: DynamoDBStandInRewrite.ARN(name)?.table ?? name)
            front.replication.withStorage { $0.destinations[key] = nil }
            forgetItems(key, front: front)
            return
        }
        if call.operation == "UpdateTimeToLive", status == 200, let name = call.body["TableName"]?.string {
            forgetItems(DynamoDBStandInProtection.TableKey(account: call.account, region: call.region, table: DynamoDBStandInRewrite.ARN(name)?.table ?? name),
                        front: front)
            return
        }
        if partiQLWrites.contains(call.operation) {
            await emitPartiQL(call, status: status)
            return
        }
        guard writes.contains(call.operation),
              let captures = front.replication.withStorage({ $0.captures.removeValue(forKey: call.requestID) }), status == 200 else { return }
        for capture in captures {
            guard let destination = destinations(of: capture.table, front: front).first(where: \.isStreaming),
                  let stream = DynamoDBStandInKinesis.Key(arn: destination.streamARN) else { continue }
            let read = try? await front.local("GetItem", ["TableName": .string(capture.table.table), "Key": capture.key, "ConsistentRead": true],
                                              account: capture.table.account, region: capture.table.region)
            let new = read?["Item"]
            noteWrite(capture.table, keyText: DynamoDBStandInReplicator.canonical(capture.key).text, item: new, front: front)
            let event: String
            switch (capture.old, new) {
            case (nil, nil): continue
            case (nil, _): event = "INSERT"
            case (_, nil): event = "REMOVE"
            default:
                if DynamoDBStandInReplicator.canonical(capture.old ?? [:]).text == DynamoDBStandInReplicator.canonical(new ?? [:]).text { continue }
                event = "MODIFY"
            }
            let record = self.record(event, capture: capture, new: new, precision: destination.precision, front: front)
            let keyText = DynamoDBStandInReplicator.canonical(capture.key).text
            DynamoDBStandInKinesis.append(record.data, partitionKey: DynamoDBStandInKinesis.partitionKey(table: capture.table.table, keyText: keyText),
                                          to: stream, front: front)
        }
    }

    /// A change record as DynamoDB writes it to Kinesis.
    static func record(_ event: String, capture: Capture, new: DynamoDBStandInJSON?, precision: String, front: DynamoDBStandInFront) -> DynamoDBStandInJSON {
        let seconds = front.replication.now.timeIntervalSince1970
        let time = precision == "MICROSECOND" ? Int64(seconds * 1_000_000) : Int64(seconds * 1000)
        var change: [String: DynamoDBStandInJSON] = [
            "ApproximateCreationDateTime": .number(String(time)), "ApproximateCreationDateTimePrecision": .string(precision), "Keys": capture.key,
            "SizeBytes": .number(String(capture.key.text.utf8.count + (capture.old?.text.utf8.count ?? 0) + (new?.text.utf8.count ?? 0))),
        ]
        change["NewImage"] = new
        change["OldImage"] = capture.old
        return [
            "awsRegion": .string(capture.table.region), "eventID": .string(UUID().uuidString.lowercased()), "eventName": .string(event),
            "userIdentity": .null, "recordFormat": "application/json", "tableName": .string(capture.table.table), "dynamodb": .object(change),
            "eventSource": "aws:dynamodb",
        ]
    }

    // MARK: Rules

    /// This file's rules.
    static let rules: [DynamoDBStandInRule] = [lifecycle, records, validation, streamNotFound, oneStream, notStreaming]

    static let enablePage = DynamoDBStandInRules.apiPage("EnableKinesisStreamingDestination")
    static let guide = DynamoDBStandInRules.guidePage("kds")

    /// Statuses.
    static let lifecycle = DynamoDBStandInRule(
        "kinesis.destinations", sources: [enablePage, DynamoDBStandInRules.apiPage("DescribeKinesisStreamingDestination"), DynamoDBStandInRules.guidePage("kds_gettingstarted")],
        summary: "EnableKinesisStreamingDestination answers ENABLING and the destination is ACTIVE a second later; Disable answers DISABLING, "
            + "then DISABLED (and DescribeKinesisStreamingDestination still lists it); Update answers UPDATING, then ACTIVE, and its "
            + "precision applies from then. The precision is MILLISECOND unless the request asks for MICROSECOND. AWS takes longer; "
            + "updates can take up to five minutes there. A deleted table's destinations go with it.", runSheet: "q15")

    /// Change records.
    static let records = DynamoDBStandInRule(
        "kinesis.records", sources: [guide, DynamoDBStandInRules.guidePage("kds_gettingstarted")],
        summary: "While a destination is ACTIVE or UPDATING, each item a PutItem, UpdateItem, DeleteItem, BatchWriteItem or TransactWriteItems "
            + "changes is written to the stream as {awsRegion, eventID, eventName INSERT|MODIFY|REMOVE, userIdentity null, recordFormat "
            + "application/json, tableName, dynamodb {ApproximateCreationDateTime in milliseconds or microseconds, "
            + "ApproximateCreationDateTimePrecision, Keys, NewImage, OldImage, SizeBytes}, eventSource aws:dynamodb}, under the MD5 of "
            + "the table and key as its partition key; a write that changes nothing writes nothing. PartiQL writes (ExecuteStatement, "
            + "BatchExecuteStatement, ExecuteTransaction) are found by reading the table before and after (a statement's records come in "
            + "the order of their keys), and Time to Live deletes, "
            + "REMOVE with the service as userIdentity, by comparing the table with what it held before the account's next request, "
            + "a Kinesis read or a settle; both only for tables of up to 1,000 items. SizeBytes is the size of the record's JSON, not "
            + "AWS's count.", runSheet: "q15")

    /// Requests refused in the stand-in's words.
    static let validation = DynamoDBStandInRule(
        "kinesis.validation", sources: [enablePage, guide],
        summary: "A StreamArn that isn't a Kinesis stream's, a stream in another account or Region (a table streams only within its own), or "
            + "a precision other than MILLISECOND and MICROSECOND is refused with ValidationException in the stand-in's words.",
        code: "ValidationException", message: "{reason}", runSheet: "q15")

    /// A stream the fake Kinesis doesn't have.
    static let streamNotFound = DynamoDBStandInRule(
        "kinesis.stream-not-found", sources: [enablePage],
        summary: "A stream the fake Kinesis doesn't have is refused with ResourceNotFoundException in the stand-in's words.",
        code: "ResourceNotFoundException", message: "The Kinesis data stream {stream} doesn't exist.", runSheet: "q15")

    /// One stream per table.
    static let oneStream = DynamoDBStandInRule(
        "kinesis.one-stream", sources: [guide],
        summary: "A table streams to one Kinesis data stream at a time: enabling another while one is ENABLING, ACTIVE, UPDATING or DISABLING "
            + "is refused with ResourceInUseException in the stand-in's words.",
        code: "ResourceInUseException", message: "The table {table} already streams to {stream} ({status}); a table streams to one Kinesis data stream at a time.",
        runSheet: "q15")

    /// Disabling or updating a destination that isn't ACTIVE.
    static let notStreaming = DynamoDBStandInRule(
        "kinesis.not-streaming", sources: [DynamoDBStandInRules.apiPage("DisableKinesisStreamingDestination"), DynamoDBStandInRules.apiPage("UpdateKinesisStreamingDestination")],
        summary: "Disabling or updating a destination the table doesn't have ACTIVE is refused with ValidationException in the stand-in's words.",
        code: "ValidationException", message: "The table {table} isn't streaming to {stream}; it must be ACTIVE first.", runSheet: "q15")
}
