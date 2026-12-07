import Foundation
@testable import PuggleDBKit
import Testing

// Shared by every suite that sets PuggleDB’s AWS test hooks; add to it rather than writing another.

/// The test hooks `AWSServiceEndpoints.override` and `NetworkHostOverrides` belong to the whole test process, and suites
/// run in parallel, so every test that sets them, reads them, or connects to a fake AWS name holds them through one
/// gate (`AWSTestHooksGate`), a fair readers-writer lock:
/// - a test that sets them as it asks holds them alone (`withOverrides`, or `exclusive` to see them cleared);
/// - the live suites, which all ask for the run’s values (`RedshiftLive.withOverrides`), share them (`withShared`).
///
/// The first sharer in sets them and the last one out clears them. Turns go in the order asked, so once a test waits
/// to hold them alone, tests that would share them wait behind it, and neither kind waits for ever in a long run. Each
/// wait has a time limit, after which the test fails with `AWSTestHooksGate.WaitedTooLong`, naming who held the hooks
/// and who waited ahead of it. A request made inside the same test’s own hold doesn’t wait behind itself: sharing again
/// joins the hold, and anything else is refused at once (`AWSTestHooksGate.Nested`).
enum AWSTestHooks {
    /// How long a test that holds the hooks alone waits for its turn: under the minute most such suites are limited to.
    static let aloneWait: Duration = .seconds(50)
    /// How long a test that shares them waits: under the three minutes the live suites are limited to.
    static let sharedWait: Duration = .seconds(150)

    private static let gate = AWSTestHooksGate()

    /// The hold the running task (and the tasks it starts) is inside, if any.
    @TaskLocal private static var held: AWSTestHooksGate.Kind?

    /// Runs `body` while this test alone holds the hooks: AWS requests go to `endpoint` (nil: nowhere set), and the host
    /// map is `hosts`, so every unmapped name under AWS’s domains is refused even when `hosts` is empty. Both are
    /// cleared afterwards, however `body` ends.
    static func withOverrides<T: Sendable>(aws endpoint: URL? = nil, hosts: [String: (host: String, port: Int)] = [:],
                                           fileID: String = #fileID, line: Int = #line,
                                           _ body: () async throws -> T) async throws -> T {
        try await hold(.alone, AWSTestHooksGate.Values(aws: endpoint, hosts: hosts), limit: aloneWait, fileID: fileID, line: line, body)
    }

    /// Runs `body` while this test alone holds the hooks, with both cleared: what PuggleDB does without them.
    static func exclusive<T: Sendable>(fileID: String = #fileID, line: Int = #line, _ body: () async throws -> T) async throws -> T {
        try await hold(.alone, AWSTestHooksGate.Values(aws: nil, hosts: nil), limit: aloneWait, fileID: fileID, line: line, body)
    }

    /// Runs `body` while the hooks are `endpoint` and `hosts`, shared with every other test that asks for the same
    /// values (the live suites’ run-wide ones) and with none that holds them alone. Inside a hold of this test’s own
    /// that shares them, it joins that hold.
    static func withShared<T>(aws endpoint: URL?, hosts: [String: (host: String, port: Int)], fileID: String = #fileID, line: Int = #line,
                              _ body: () async throws -> T) async throws -> T {
        try await hold(.shared, AWSTestHooksGate.Values(aws: endpoint, hosts: hosts), limit: sharedWait, fileID: fileID, line: line, body)
    }

    /// Runs `body` with `hosts` added to the host map that this test shares (`withShared`), for names of its own that
    /// aren’t under AWS’s domains, so the other tests sharing it keep theirs; the names go when `body` ends.
    static func withSharedHosts<T>(_ hosts: [String: (host: String, port: Int)], fileID: String = #fileID, line: Int = #line,
                                   _ body: () async throws -> T) async throws -> T {
        guard held == .shared else {
            throw AWSTestHooksGate.Nested(description: "\(AWSTestHooksGate.holderName(fileID: fileID, line: line)) adds host names to the map it shares, "
                                          + "but holds no shared turn: call it inside withShared (RedshiftLive.withOverrides).")
        }
        let added = AWSTestHooksGate.Values(aws: nil, hosts: hosts).hosts ?? [:]
        try await gate.add(added)
        do {
            let result = try await body()
            await gate.remove(added)
            return result
        } catch {
            await gate.remove(added)
            throw error
        }
    }

    private static func hold<T>(_ kind: AWSTestHooksGate.Kind, _ values: AWSTestHooksGate.Values, limit: Duration, fileID: String, line: Int,
                                _ body: () async throws -> T) async throws -> T {
        let holder = AWSTestHooksGate.holderName(fileID: fileID, line: line)
        if let held {
            // Waiting would be waiting behind this test’s own hold.
            guard held == .shared, kind == .shared else {
                throw AWSTestHooksGate.Nested(description: "\(holder) asks for the AWS test hooks \(AWSTestHooksGate.name(kind)) inside a turn of its "
                                              + "own that holds them \(AWSTestHooksGate.name(held)), which it would wait behind.")
            }
            return try await body()
        }
        let ticket = try await gate.enter(kind, values: values, holder: holder, limit: limit)
        do {
            let result = try await $held.withValue(kind) { try await body() }
            await gate.leave(ticket)
            return result
        } catch {
            await gate.leave(ticket)
            throw error
        }
    }
}

/// The gate for PuggleDB’s AWS test hooks (`AWSTestHooks`): a fair readers-writer lock that one test holds alone, or
/// any number share with the same values. Waiters get their turns in the order they asked, a run of sharers together,
/// so a sharer that comes after a test waiting to hold the hooks alone waits behind it. The gate sets the hooks as each
/// turn begins and clears them as it ends: for sharers, as the first comes in and the last goes.
actor AWSTestHooksGate {
    enum Kind: Sendable, Equatable {
        case shared
        case alone
    }

    /// What a turn sets the hooks to: AWS requests’ endpoint, and the host map (nil: no map at all).
    struct Values: Sendable, Equatable {
        struct Address: Sendable, Hashable {
            var host: String
            var port: Int
        }

        var aws: URL?
        var hosts: [String: Address]?

        init(aws: URL?, hosts: [String: (host: String, port: Int)]?) {
            self.aws = aws
            self.hosts = hosts?.mapValues { Address(host: $0.host, port: $0.port) }
        }

        /// No endpoint and no map: the hooks cleared.
        static let cleared = Values(aws: nil, hosts: nil)

        /// Sets the process's hooks to `values`, with `extra` names in the map besides.
        static func setHooks(_ values: Values, adding extra: [String: Address]) {
            AWSServiceEndpoints.override = values.aws
            if let hosts = values.hosts {
                NetworkHostOverrides.set(hosts.merging(extra) { own, _ in own }.mapValues { (host: $0.host, port: $0.port) })
            } else {
                NetworkHostOverrides.clear()
            }
        }
    }

    /// Why a test gave up waiting for its turn at the hooks: who held them and who waited ahead of it.
    struct WaitedTooLong: Error, CustomStringConvertible {
        var description: String
    }

    /// Why a test was refused a turn inside its own: it would have waited behind itself.
    struct Nested: Error, CustomStringConvertible {
        var description: String
    }

    private struct Waiter {
        var ticket: Int
        var kind: Kind
        var values: Values
        var holder: String
        var continuation: CheckedContinuation<Void, any Error>
    }

    private var waiting: [Waiter] = []
    /// The sharers’ holders by ticket, and the values they share while any hold the hooks.
    private var sharers: [Int: String] = [:]
    private var shared: Values?
    /// Names sharers added to the map they share (`AWSTestHooks.withSharedHosts`), each with how many added it.
    private var extraHosts: [String: (address: Values.Address, count: Int)] = [:]
    /// The holder alone and its ticket.
    private var alone: (ticket: Int, holder: String)?
    private var lastTicket = 0
    /// Sets the hooks a turn holds: the process's, but for a gate a test makes of its own.
    private let apply: @Sendable (Values, [String: Values.Address]) -> Void

    init(apply: @escaping @Sendable (Values, [String: Values.Address]) -> Void = Values.setHooks) {
        self.apply = apply
    }

    /// How many wait for a turn, for tests of the gate itself.
    var queued: Int { waiting.count }

    /// The test asking, as the gate names it: the test function’s name where it’s known, and the call’s file and line.
    nonisolated static func holderName(fileID: String, line: Int) -> String {
        let place = "\(fileID.split(separator: "/").last.map(String.init) ?? fileID):\(line)"
        guard let test = Test.current else { return place }
        return "\(test.name) (\(place))"
    }

    /// Waits for a turn of `kind` with `values` and returns its ticket for `leave(_:)`, once the hooks are set as it
    /// asks. Throws `WaitedTooLong` when the turn hasn’t come after `limit`, and `CancellationError` when the task is
    /// cancelled first; a sharer asking for other values than the ones shared waits until no one shares them.
    func enter(_ kind: Kind, values: Values, holder: String, limit: Duration) async throws -> Int {
        lastTicket += 1
        let ticket = lastTicket
        if waiting.isEmpty, canEnter(kind, values: values) {
            begin(ticket, kind, values: values, holder: holder)
            return ticket
        }
        let timer = Task { [weak self] in
            try? await Task.sleep(for: limit)
            guard !Task.isCancelled else { return }
            await self?.giveUp(ticket, .waitedTooLong(limit))
        }
        defer { timer.cancel() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                waiting.append(Waiter(ticket: ticket, kind: kind, values: values, holder: holder, continuation: continuation))
            }
        } onCancel: {
            Task { [weak self] in await self?.giveUp(ticket, .cancelled) }
        }
        return ticket
    }

    /// Ends the turn `ticket` holds, clearing the hooks when no one holds them any more, and lets the next ones in.
    func leave(_ ticket: Int) {
        if alone?.ticket == ticket {
            alone = nil
            apply(.cleared, [:])
        } else if sharers.removeValue(forKey: ticket) != nil, sharers.isEmpty {
            shared = nil
            extraHosts = [:]
            apply(.cleared, [:])
        }
        admitWaiting()
    }

    /// Adds names to the map the sharers share.
    func add(_ hosts: [String: Values.Address]) throws {
        guard let shared else { throw Nested(description: "Host names were added to a map no one shares.") }
        for (name, address) in hosts {
            let count = extraHosts[name]?.count ?? 0
            extraHosts[name] = (address, count + 1)
        }
        apply(shared, extraHosts.mapValues(\.address))
    }

    /// Takes away names `add(_:)` added, once every sharer that added one has.
    func remove(_ hosts: [String: Values.Address]) {
        for name in hosts.keys {
            guard let entry = extraHosts[name] else { continue }
            extraHosts[name] = entry.count > 1 ? (entry.address, entry.count - 1) : nil
        }
        if let shared { apply(shared, extraHosts.mapValues(\.address)) }
    }

    private func canEnter(_ kind: Kind, values: Values) -> Bool {
        switch kind {
        case .alone: alone == nil && sharers.isEmpty
        case .shared: alone == nil && (shared == nil || shared == values)
        }
    }

    private func begin(_ ticket: Int, _ kind: Kind, values: Values, holder: String) {
        switch kind {
        case .alone:
            alone = (ticket, holder)
            apply(values, [:])
        case .shared:
            if sharers.isEmpty {
                shared = values
                apply(values, [:])
            }
            sharers[ticket] = holder
        }
    }

    /// Lets waiters in from the front of the line while their turn can begin: one alone, or a run of sharers.
    private func admitWaiting() {
        while let next = waiting.first, canEnter(next.kind, values: next.values) {
            waiting.removeFirst()
            begin(next.ticket, next.kind, values: next.values, holder: next.holder)
            next.continuation.resume()
            if next.kind == .alone { return }
        }
    }

    /// Why a waiter leaves the line before its turn.
    private enum Leaving {
        case waitedTooLong(Duration)
        case cancelled
    }

    /// Takes a waiter out of line, if its turn hasn’t come, with the error it fails with; the ones behind it may then go in.
    private func giveUp(_ ticket: Int, _ reason: Leaving) {
        guard let index = waiting.firstIndex(where: { $0.ticket == ticket }) else { return }
        let failure: any Error
        switch reason {
        case .waitedTooLong(let limit): failure = waitedTooLong(waiting[index], ahead: waiting[..<index], limit: limit)
        case .cancelled: failure = CancellationError()
        }
        let waiter = waiting.remove(at: index)
        waiter.continuation.resume(throwing: failure)
        admitWaiting()
    }

    /// The failure of `waiter`, which waited `limit`: who held the hooks, and who waited ahead of it.
    private func waitedTooLong(_ waiter: Waiter, ahead: ArraySlice<Waiter>, limit: Duration) -> WaitedTooLong {
        var holders: [String] = []
        if let alone { holders.append("\(alone.holder), alone") }
        holders += sharers.sorted { $0.key < $1.key }.map { "\($0.value), shared" }
        var sentence = "\(waiter.holder) waited \(limit) to hold PuggleDB’s AWS test hooks \(Self.name(waiter.kind)) and didn’t get them. They were held by "
            + (holders.isEmpty ? "no one" : holders.joined(separator: "; ")) + "."
        if !ahead.isEmpty {
            sentence += " Waiting ahead of it: " + ahead.map { "\($0.holder), \(Self.name($0.kind))" }.joined(separator: "; ") + "."
        }
        return WaitedTooLong(description: sentence)
    }

    /// "alone" or "shared".
    nonisolated static func name(_ kind: Kind) -> String {
        kind == .alone ? "alone" : "shared"
    }
}

/// A lock for async code that lets one holder in at a time (or a few), the others in the order they came.
actor AsyncGate {
    private var places: Int
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(places: Int = 1) {
        self.places = places
    }

    /// Waits until the gate has a place free, and holds it.
    func enter() async {
        guard places == 0 else {
            places -= 1
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    /// Lets the next one in, or frees the place.
    func leave() {
        if waiting.isEmpty {
            places += 1
        } else {
            waiting.removeFirst().resume()
        }
    }
}
