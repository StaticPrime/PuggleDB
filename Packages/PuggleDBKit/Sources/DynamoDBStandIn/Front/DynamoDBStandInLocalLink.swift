import Foundation
import os
import PuggleDBKit

/// The front's way to DynamoDB local: each request signed again for the partition it belongs to, sent over plain HTTP to
/// 127.0.0.1, and the reply as it came.
///
/// DynamoDB local keeps a database per access key ID and region, and checks only that a key ID is letters and digits
/// [usage]. So the stand-in signs every request with `P<account>` ("P123456789012") for the region the caller signed
/// for: everyone signing for an account shares its tables, as on AWS, while accounts and regions stay apart. The
/// stand-in's own scratch work uses `PUGGLEDBSTANDIN`, which no caller sees.
///
/// Table changes (CreateTable, and UpdateTable: a global secondary index created or deleted, capacity, an index's
/// capacity, the billing mode, the stream) go to DynamoDB local at most `ChangeGate.limit` at a time, an index change
/// held until DynamoDB local has finished it, and are sent again when DynamoDB local fails one with a 500 and its
/// description shows the change wasn't made, or the table to create isn't there (`ChangeGate`).
/// [usage] https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/DynamoDBLocal.UsageNotes.html
package final class DynamoDBStandInLocalLink: Sendable {
    /// One reply from DynamoDB local.
    package struct Reply: Sendable {
        package var status: Int
        /// Header names in lower case.
        package var headers: [String: String]
        package var body: Data
    }

    /// Why DynamoDB local couldn't be reached, in a sentence.
    package struct Unreachable: Error, Sendable {
        package var reason: String
    }

    /// The key the stand-in's own work signs with.
    package static let scratchAccessKeyID = "PUGGLEDBSTANDIN"

    /// DynamoDB local's address: "http://127.0.0.1:16123".
    package let baseURL: URL
    private let session: URLSession
    /// Whether `close()` has let the connections go: no request starts after it, so work still under way when the
    /// stand-in stops (an index change waiting for DynamoDB local to finish it) gets `Unreachable` instead of a task
    /// in an invalidated session.
    private let closed = OSAllocatedUnfairLock(initialState: false)
    private let changeGate = ChangeGate()
    /// Where a table change sent again is recorded (`localResent`).
    private let events: DynamoDBStandInEvents?

    package init(baseURL: URL, events: DynamoDBStandInEvents? = nil) {
        self.baseURL = baseURL
        self.events = events
        let configuration = URLSessionConfiguration.ephemeral
        // Straight to 127.0.0.1, never through a proxy the Mac has set.
        configuration.connectionProxyDictionary = [:]
        configuration.httpMaximumConnectionsPerHost = 32
        configuration.timeoutIntervalForRequest = 120
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: configuration)
    }

    /// The access key ID that holds `account`'s tables in DynamoDB local.
    package static func partitionKey(ofAccount account: String) -> String {
        "P" + account
    }

    /// Sends `body` as `target` ("DynamoDB_20120810.PutItem") for `account` in `region`, signed as DynamoDB local's
    /// partition for them. Throws `Unreachable` when DynamoDB local doesn't answer.
    package func send(target: String, body: Data, account: String, region: String) async throws(Unreachable) -> Reply {
        try await send(target: target, body: body, accessKeyID: Self.partitionKey(ofAccount: account), region: region)
    }

    /// Sends `body` as `target`, signed with `accessKeyID` for `region`. A table change waits for the change gate, is
    /// sent again after a 500 that DynamoDB local's description shows didn't make it, and holds the gate until DynamoDB
    /// local is done with it.
    package func send(target: String, body: Data, accessKeyID: String, region: String) async throws(Unreachable) -> Reply {
        guard let change = TableChange(target: target, body: body) else {
            return try await exchange(target: target, body: body, accessKeyID: accessKeyID, region: region)
        }
        await changeGate.enter()
        var reply: Reply
        do {
            // What the settings were before, for telling a change DynamoDB local failed from one it made.
            let before = change.settings.isEmpty ? nil : try? await describe(change.table, accessKeyID: accessKeyID, region: region)
            reply = try await exchange(target: target, body: body, accessKeyID: accessKeyID, region: region)
            var attempt = 1
            while reply.status >= 500, attempt < ChangeGate.attempts,
                  await isUnmade(change, before: before, accessKeyID: accessKeyID, region: region) {
                try? await Task.sleep(for: .milliseconds(200 * attempt))
                attempt += 1
                events?.record(.localResent(operation: change.operation, table: change.table, attempt: attempt))
                reply = try await exchange(target: target, body: body, accessKeyID: accessKeyID, region: region)
            }
        } catch {
            await changeGate.leave()
            throw error
        }
        guard reply.status == 200 else {
            await changeGate.leave()
            return reply
        }
        Task {
            await waitUntilIndexesSettle(table: change.table, accessKeyID: accessKeyID, region: region)
            await changeGate.leave()
        }
        return reply
    }

    /// Whether DynamoDB local left `change` unmade when it failed it: a table to create isn't there, or an UpdateTable
    /// shows unmade in the table's description (`TableChange.isUnmade(before:after:)`). False when it can't tell.
    private func isUnmade(_ change: TableChange, before: DynamoDBStandInJSON?, accessKeyID: String, region: String) async -> Bool {
        guard change.isCreation else {
            return change.isUnmade(before: before, after: try? await describe(change.table, accessKeyID: accessKeyID, region: region))
        }
        guard let reply = try? await exchange(target: DynamoDBStandInRouter.dynamoDBPrefix + ".DescribeTable",
                                              body: DynamoDBStandInJSON.object(["TableName": .string(change.table)]).data,
                                              accessKeyID: accessKeyID, region: region) else { return false }
        return TableChange.isMissing(status: reply.status, body: reply.body)
    }

    /// A CreateTable, or an UpdateTable: its table, the global secondary index it creates or deletes, and the other
    /// settings it changes.
    struct TableChange {
        var table: String
        /// A CreateTable, sent again after a 500 only while DynamoDB local says the table isn't there. DynamoDB local fails
        /// a CreateTable with a 500 while other tables are made or changed, and doesn't make the table then.
        var isCreation = false
        var created: String?
        var deleted: String?
        /// The settings it changes besides an index made or dropped: capacity, an index's capacity, the billing mode
        /// and the stream, each with the value asked for and how DynamoDB local's description reads it. A change of
        /// anything else (encryption, table class, deletion protection) has none, so it's paced but never sent again.
        var settings: [Setting]

        struct Setting {
            /// What it is, for tests: "BillingMode", "ProvisionedThroughput", "by-status ProvisionedThroughput",
            /// "StreamSpecification".
            var name: String
            var asked: String
            /// The setting as DynamoDB local's description of the table (DescribeTable's `Table`) has it.
            var read: (DynamoDBStandInJSON) -> String
        }

        /// Nil for any other request.
        init?(target: String, body: Data) {
            let creation = target == DynamoDBStandInRouter.dynamoDBPrefix + ".CreateTable"
            guard creation || target == DynamoDBStandInRouter.dynamoDBPrefix + ".UpdateTable", let json = DynamoDBStandInJSON(data: body),
                  let table = json["TableName"]?.string else { return nil }
            self.table = table
            guard !creation else {
                isCreation = true
                settings = []
                return
            }
            let updates = json["GlobalSecondaryIndexUpdates"]?.array ?? []
            created = updates.lazy.compactMap { $0["Create"]?["IndexName"]?.string }.first
            deleted = updates.lazy.compactMap { $0["Delete"]?["IndexName"]?.string }.first
            settings = []
            if let mode = json["BillingMode"]?.string {
                settings.append(Setting(name: "BillingMode", asked: mode, read: Self.billingMode))
            }
            if let throughput = json["ProvisionedThroughput"] {
                settings.append(Setting(name: "ProvisionedThroughput", asked: Self.capacity(throughput), read: { Self.capacity($0["ProvisionedThroughput"]) }))
            }
            for update in updates {
                guard let index = update["Update"]?["IndexName"]?.string, let throughput = update["Update"]?["ProvisionedThroughput"] else { continue }
                settings.append(Setting(name: index + " ProvisionedThroughput", asked: Self.capacity(throughput),
                                        read: { Self.capacity(Self.index(index, in: $0)?["ProvisionedThroughput"]) }))
            }
            if let stream = json["StreamSpecification"] {
                settings.append(Setting(name: "StreamSpecification", asked: Self.stream(stream), read: { Self.stream($0["StreamSpecification"]) }))
            }
        }

        /// Whether DynamoDB local's description of the table after a 500 shows the change not made. An index to create
        /// isn't there, or one to delete is still ACTIVE (`isUnmade(in:)`). Otherwise every setting reads as it did
        /// `before` the change, and one of them was asked to be something else. False when it can't tell.
        func isUnmade(before: DynamoDBStandInJSON?, after: DynamoDBStandInJSON?) -> Bool {
            if created != nil || deleted != nil { return isUnmade(in: after) }
            guard let before, let after, !settings.isEmpty else { return false }
            let was = settings.map { $0.read(before) }
            return settings.map { $0.read(after) } == was && zip(settings, was).contains { $0.asked != $1 }
        }

        /// "CreateTable" or "UpdateTable".
        var operation: String {
            isCreation ? "CreateTable" : "UpdateTable"
        }

        /// Whether DynamoDB local's answer to DescribeTable says the table isn't there: a 400 ResourceNotFoundException.
        static func isMissing(status: Int, body: Data) -> Bool {
            guard status == 400, let type = DynamoDBStandInJSON(data: body)?["__type"]?.string else { return false }
            return type.hasSuffix("ResourceNotFoundException")
        }

        /// "8/4": read and write capacity units, as asked or described; "-" when there are none.
        static func capacity(_ throughput: DynamoDBStandInJSON?) -> String {
            guard let throughput, let read = throughput["ReadCapacityUnits"]?.int, let write = throughput["WriteCapacityUnits"]?.int else { return "-" }
            return "\(read)/\(write)"
        }

        /// The billing mode a description shows: PROVISIONED when it gives none.
        static func billingMode(_ description: DynamoDBStandInJSON) -> String {
            description["BillingModeSummary"]?["BillingMode"]?.string ?? "PROVISIONED"
        }

        /// "NEW_IMAGE" for a stream on with its view type, "off" for none, as asked or described.
        static func stream(_ specification: DynamoDBStandInJSON?) -> String {
            guard specification?["StreamEnabled"]?.bool == true else { return "off" }
            return specification?["StreamViewType"]?.string ?? "on"
        }

        /// The index `name` in a description.
        static func index(_ name: String, in description: DynamoDBStandInJSON) -> DynamoDBStandInJSON? {
            description["GlobalSecondaryIndexes"]?.array?.first { $0["IndexName"]?.string == name }
        }

        /// Whether DynamoDB local's `description` of the table (its DescribeTable `Table`) shows the change not made:
        /// the index to create isn't there, or the one to delete is still ACTIVE. False when it can't tell.
        func isUnmade(in description: DynamoDBStandInJSON?) -> Bool {
            guard let description else { return false }
            let indexes = description["GlobalSecondaryIndexes"]?.array ?? []
            func status(_ name: String) -> String? {
                indexes.first { $0["IndexName"]?.string == name }.map { $0["IndexStatus"]?.string ?? "" }
            }
            if let created { return status(created) == nil }
            if let deleted { return status(deleted) == "ACTIVE" }
            return false
        }
    }

    /// DynamoDB local's own description of `table` (DescribeTable's `Table`); nil when it doesn't give one.
    private func describe(_ table: String, accessKeyID: String, region: String) async throws(Unreachable) -> DynamoDBStandInJSON? {
        let reply = try await exchange(target: DynamoDBStandInRouter.dynamoDBPrefix + ".DescribeTable",
                                       body: DynamoDBStandInJSON.object(["TableName": .string(table)]).data, accessKeyID: accessKeyID, region: region)
        return reply.status == 200 ? DynamoDBStandInJSON(data: reply.body)?["Table"] : nil
    }

    /// Waits until DynamoDB local's own description of `table` has no index CREATING or DELETING (about a second
    /// after the change), the table is gone, or DynamoDB local stops answering; at most `ChangeGate.hold`.
    private func waitUntilIndexesSettle(table: String, accessKeyID: String, region: String) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: ChangeGate.hold)
        while clock.now < deadline {
            guard let described = try? await describe(table, accessKeyID: accessKeyID, region: region) else { return }
            let indexes = described["GlobalSecondaryIndexes"]?.array ?? []
            if !indexes.contains(where: { ["CREATING", "DELETING"].contains($0["IndexStatus"]?.string ?? "") }) { return }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Sends `body` as `target`, signed with `accessKeyID` for `region`, as it is.
    private func exchange(target: String, body: Data, accessKeyID: String, region: String) async throws(Unreachable) -> Reply {
        let date = Date()
        let host = baseURL.port.map { "\(baseURL.host ?? "127.0.0.1"):\($0)" } ?? (baseURL.host ?? "127.0.0.1")
        let headers: [(name: String, value: String)] = [("content-type", "application/x-amz-json-1.0"), ("host", host),
                                                        ("x-amz-date", AWSRequestSignature.amzDate(date)), ("x-amz-target", target)]
        let authorization = AWSRequestSignature.authorization(method: "POST", headers: headers, body: body,
                                                              credentials: AWSCredentials(accessKeyID: accessKeyID, secretAccessKey: "standin"),
                                                              region: region, service: "dynamodb", date: date)
        var request = URLRequest(url: baseURL)
        request.httpMethod = "POST"
        for header in headers where header.name != "host" { request.setValue(header.value, forHTTPHeaderField: header.name) }
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.httpBody = body
        do {
            let (data, response) = try await data(for: request)
            guard let http = response as? HTTPURLResponse else { throw Unreachable(reason: "its reply wasn't HTTP") }
            var fields: [String: String] = [:]
            for (name, value) in http.allHeaderFields {
                fields[String(describing: name).lowercased()] = String(describing: value)
            }
            return Reply(status: http.statusCode, headers: fields, body: data)
        } catch let error as Unreachable {
            throw error
        } catch {
            throw Unreachable(reason: error.localizedDescription)
        }
    }

    /// Waits until DynamoDB local answers a signed ListTables with 200, at most `timeout`. Throws `Unreachable` with
    /// the last reason when it doesn't.
    package func waitUntilReady(timeout: Duration) async throws(Unreachable) {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        var reason = "it didn't answer"
        while clock.now < deadline {
            do {
                let reply = try await send(target: "DynamoDB_20120810.ListTables", body: Data("{}".utf8), accessKeyID: Self.scratchAccessKeyID,
                                           region: "us-east-1")
                if reply.status == 200 { return }
                reason = "it answered ListTables with \(reply.status)"
            } catch {
                reason = error.reason
            }
            try? await Task.sleep(for: .milliseconds(200))
        }
        throw Unreachable(reason: reason)
    }

    /// `request`'s reply from the session, unless the link is closed (`Unreachable` then). The check and the start
    /// are one step under `closed`'s lock, so `close()` can't come between them.
    private func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let task = OSAllocatedUnfairLock<URLSessionDataTask?>(initialState: nil)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(Data, URLResponse), any Error>) in
                let started = closed.withLock { isClosed -> Bool in
                    guard !isClosed else { return false }
                    let dataTask = session.dataTask(with: request) { data, response, error in
                        if let data, let response {
                            continuation.resume(returning: (data, response))
                        } else {
                            continuation.resume(throwing: error ?? URLError(.badServerResponse))
                        }
                    }
                    task.withLock { $0 = dataTask }
                    dataTask.resume()
                    return true
                }
                if !started { continuation.resume(throwing: Unreachable(reason: "the stand-in has stopped")) }
            }
        } onCancel: {
            task.withLock { $0 }?.cancel()
        }
    }

    /// Lets go of the connections; requests after it get `Unreachable`.
    package func close() {
        closed.withLock { isClosed in
            isClosed = true
            session.invalidateAndCancel()
        }
    }

    /// DynamoDB local builds or drops an index in about a second after UpdateTable answers, and takes at most five
    /// tables' index changes at a time in one database: a sixth is refused with LimitExceededException ("Subscriber
    /// limit exceeded: Only 5 tables with online indexes can be created simultaneously"), and with five or more at once
    /// it fails some with a 500 InternalFailure (observed with 3.3.2; up to four at once never failed). AWS has no such
    /// limit across tables, and the live suites change indexes side by side, so the stand-in sends at most `limit` table
    /// changes at a time, leaving room for tests that change indexes on DynamoDB local directly.
    ///
    /// DynamoDB local also fails CreateTable and UpdateTable with a 500 InternalFailure while other tables are made
    /// and changed at the same time, more often the more there are: with two clients doing so side by side 0.1% of
    /// CreateTables and 0.7% of UpdateTables, with four 2.4% and 4.3%, with eight 18% and 20% (3.3.2). DeleteTable,
    /// writes and reads never failed so. A table it failed to create wasn't there, and a capacity
    /// change it failed wasn't made, every time; so a change failed that way that DynamoDB local's description shows
    /// unmade, or a table to create that it says isn't there, is sent again, up to `attempts` times.
    actor ChangeGate {
        /// Table changes in flight to DynamoDB local at once.
        static let limit = 2
        /// The longest a change holds its place while DynamoDB local finishes it.
        static let hold: Duration = .seconds(15)
        /// How many times a table change is sent while DynamoDB local fails it with a 500 without making it.
        static let attempts = 5

        private var running = 0
        private var waiting: [CheckedContinuation<Void, Never>] = []

        /// Takes a place, waiting for one when all are taken.
        func enter() async {
            if running < Self.limit {
                running += 1
                return
            }
            await withCheckedContinuation { waiting.append($0) }
        }

        /// Gives the place to the next one waiting, or back.
        func leave() {
            if waiting.isEmpty {
                running -= 1
            } else {
                waiting.removeFirst().resume()
            }
        }
    }
}
