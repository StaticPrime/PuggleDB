import Foundation
import os

/// What a local DynamoDB stand-in saw, in order, for tests to check what a client did: `dynamodb-standin` writes each
/// as a JSON line on standard error (`{"event":"awsRequest","host":…}`, keys sorted).
///
/// An event is a name and its fields, so each rule area adds its own events (`replicated`, `export`, `import`) with a
/// constructor in its own file.
public struct DynamoDBStandInEvent: Sendable, Hashable {
    /// One field's value.
    public enum Value: Sendable, Hashable {
        case text(String)
        case number(Int)
        case flag(Bool)
        case list([String])
        case null
    }

    /// "awsRequest", "refused", "gap", "fault", "state", "proxyConnect".
    public var name: String
    public var fields: [String: Value]

    public init(_ name: String, _ fields: [String: Value]) {
        self.name = name
        self.fields = fields
    }

    /// A field's text; nil when it's missing or not text.
    public func text(_ field: String) -> String? {
        if case .text(let text) = fields[field] { return text }
        return nil
    }

    /// A field's number; nil when it's missing or not a number.
    public func number(_ field: String) -> Int? {
        if case .number(let number) = fields[field] { return number }
        return nil
    }

    /// A field's flag; nil when it's missing or not a flag.
    public func flag(_ field: String) -> Bool? {
        if case .flag(let flag) = fields[field] { return flag }
        return nil
    }

    /// The event as one JSON object on one line, keys sorted.
    public var jsonLine: String {
        var object: [String: Any] = ["event": name]
        for (key, value) in fields {
            switch value {
            case .text(let text): object[key] = text
            case .number(let number): object[key] = number
            case .flag(let flag): object[key] = flag
            case .list(let list): object[key] = list
            case .null: object[key] = NSNull()
            }
        }
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: The front's events

    /// A request was answered: the service ("dynamodb", "monitoring", "sts"…), the action, the status sent, the host its
    /// signature was made for and what that host is (`DynamoDBStandInHosts.Kind`), the region and account it was signed
    /// for, the table it's about, and how long it took.
    public static func awsRequest(service: String, action: String, status: Int, host: String?, hostKind: String?, region: String?, account: String?,
                                  table: String?, milliseconds: Int) -> Self {
        DynamoDBStandInEvent("awsRequest", ["service": .text(service), "action": .text(action), "status": .number(status),
                                            "host": host.map(Value.text) ?? .null, "hostKind": hostKind.map(Value.text) ?? .null,
                                            "region": region.map(Value.text) ?? .null, "account": account.map(Value.text) ?? .null,
                                            "table": table.map(Value.text) ?? .null, "ms": .number(milliseconds)])
    }

    /// DynamoDB local failed a request with a 500: the operation, the status and DynamoDB local's words, which the
    /// caller got in AWS's.
    public static func localFailure(operation: String, status: Int, message: String) -> Self {
        DynamoDBStandInEvent("localFailure", ["operation": .text(operation), "status": .number(status), "message": .text(message)])
    }

    /// DynamoDB local failed an index change with a 500 without making it, and the stand-in sent it again: the table,
    /// and the attempt that comes next (2 for the first time again).
    public static func localResent(operation: String, table: String, attempt: Int) -> Self {
        DynamoDBStandInEvent("localResent", ["operation": .text(operation), "table": .text(table), "attempt": .number(attempt)])
    }

    /// A request was refused before it was answered: AWS's code, its words, and the `Host` it was sent with.
    public static func refused(reason: String, message: String, host: String?) -> Self {
        DynamoDBStandInEvent("refused", ["reason": .text(reason), "message": .text(message), "host": host.map(Value.text) ?? .null])
    }

    /// Something AWS does that the stand-in doesn't: what.
    public static func gap(what: String) -> Self {
        DynamoDBStandInEvent("gap", ["what": .text(what)])
    }

    /// A fault rule acted: its ID and what it did.
    public static func fault(id: String, action: String) -> Self {
        DynamoDBStandInEvent("fault", ["id": .text(id), "action": .text(action)])
    }

    /// A table, index, replica or other resource changed state.
    public static func state(resource: String, from: String, to: String) -> Self {
        DynamoDBStandInEvent("state", ["resource": .text(resource), "from": .text(from), "to": .text(to)])
    }

    /// A control request with the run's token: its method and command ("POST settle").
    public static func control(command: String) -> Self {
        DynamoDBStandInEvent("control", ["command": .text(command)])
    }

    /// A CONNECT through the proxy: the host asked for, and whether it was let through.
    public static func proxyConnect(host: String, allowed: Bool) -> Self {
        DynamoDBStandInEvent("proxyConnect", ["host": .text(host), "allowed": .flag(allowed)])
    }
}

/// Where a stand-in's events go: a stream for `dynamodb-standin` to write out, and the latest ones kept in memory for
/// tests that run the stand-in in their own process.
public final class DynamoDBStandInEvents: Sendable {
    /// Every event as it happens. Only the newest 10,000 wait for a reader.
    public let stream: AsyncStream<DynamoDBStandInEvent>
    private let continuation: AsyncStream<DynamoDBStandInEvent>.Continuation
    /// The newest events, each with its number (the first event recorded is 1), and the last number given.
    private let kept = OSAllocatedUnfairLock<(last: Int, events: [(number: Int, event: DynamoDBStandInEvent)])>(initialState: (0, []))
    /// How many events `recorded` keeps.
    static let keptCount = 10_000

    public init() {
        (stream, continuation) = AsyncStream<DynamoDBStandInEvent>.makeStream(bufferingPolicy: .bufferingNewest(Self.keptCount))
    }

    /// Records `event`.
    public func record(_ event: DynamoDBStandInEvent) {
        kept.withLock { kept in
            kept.last += 1
            kept.events.append((kept.last, event))
            if kept.events.count > Self.keptCount { kept.events.removeFirst(kept.events.count - Self.keptCount) }
        }
        continuation.yield(event)
    }

    /// The newest events, oldest first.
    public var recorded: [DynamoDBStandInEvent] {
        kept.withLock { $0.events.map(\.event) }
    }

    /// The kept events numbered after `number`, oldest first, with their numbers, and the last number given so far: what
    /// the control endpoint's `GET events?after=` answers, for clients that can't read the events file (a sandboxed app).
    public func recorded(after number: Int) -> (events: [(number: Int, event: DynamoDBStandInEvent)], last: Int) {
        kept.withLock { state -> (events: [(number: Int, event: DynamoDBStandInEvent)], last: Int) in
            let newer: [(number: Int, event: DynamoDBStandInEvent)] = state.events.filter { entry in entry.number > number }
            return (newer, state.last)
        }
    }

    /// Ends the stream.
    func finish() {
        continuation.finish()
    }
}
