import Foundation
import os
import Testing
@testable import PuggleDBKit

/// The gate every test holding PuggleDB's AWS test hooks goes through (`AWSTestHooksGate`), on a gate of each test's
/// own whose hooks are a recorder rather than the process's: sharers together and one test alone, turns in the order
/// asked with sharers behind a test waiting to hold it alone, time limits that name who held it, and the names sharers
/// add to the map they share.
@Suite("AWS test hooks' gate", .timeLimit(.minutes(1)))
struct AWSTestHooksGateTests {
    typealias Gate = AWSTestHooksGate
    typealias Values = AWSTestHooksGate.Values

    /// What a gate set its hooks to, in order: the endpoint's port, or "cleared".
    final class Recorder: Sendable {
        private let applied = OSAllocatedUnfairLock(initialState: [String]())

        var log: [String] { applied.withLock { $0 } }

        func record(_ values: Values, _ extra: [String: Values.Address]) {
            let text = values.hosts == nil ? "cleared" : (values.aws?.port.map(String.init) ?? "-") + (extra.isEmpty ? "" : "+" + extra.keys.sorted().joined(separator: ","))
            applied.withLock { $0.append(text) }
        }
    }

    /// A turn's values: AWS requests to 127.0.0.1:`port`, and an empty map.
    static func values(_ port: Int) -> Values {
        Values(aws: URL(string: "http://127.0.0.1:\(port)"), hosts: [:])
    }

    /// A gate whose hooks are `recorder`.
    static func gate(_ recorder: Recorder) -> Gate {
        Gate(apply: { values, extra in recorder.record(values, extra) })
    }

    /// A turn asked for on a task of its own, and whether it has begun.
    struct Turn: Sendable {
        let task: Task<Int, any Error>
        let began: OSAllocatedUnfairLock<Bool>

        /// Whether the turn begins within `seconds`.
        func begins(within seconds: Double) async -> Bool {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline {
                if began.withLock({ $0 }) { return true }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return began.withLock { $0 }
        }
    }

    /// Asks `gate` for a turn of `kind` with `values(port)` on a task of its own.
    static func turn(_ gate: Gate, _ kind: Gate.Kind, port: Int, holder: String, limit: Duration = .seconds(5)) -> Turn {
        let began = OSAllocatedUnfairLock(initialState: false)
        let task = Task {
            let ticket = try await gate.enter(kind, values: Self.values(port), holder: holder, limit: limit)
            began.withLock { $0 = true }
            return ticket
        }
        return Turn(task: task, began: began)
    }

    @Test("Sharers with the same values hold the gate together: the first in sets the hooks, the last out clears them, and one alone gets it then")
    func sharing() async throws {
        let recorder = Recorder()
        let gate = Self.gate(recorder)
        let first = try await gate.enter(.shared, values: Self.values(1), holder: "first", limit: .seconds(5))
        let second = try await gate.enter(.shared, values: Self.values(1), holder: "second", limit: .seconds(5))
        #expect(recorder.log == ["1"])
        await gate.leave(first)
        #expect(recorder.log == ["1"])
        await gate.leave(second)
        #expect(recorder.log == ["1", "cleared"])
        let alone = try await gate.enter(.alone, values: Self.values(2), holder: "alone", limit: .seconds(5))
        await gate.leave(alone)
        #expect(recorder.log == ["1", "cleared", "2", "cleared"])
    }

    @Test("One test alone waits for the sharers in, and a sharer that comes after it waits behind it rather than joining them; turns go in the order asked")
    func writerFirst() async throws {
        let recorder = Recorder()
        let gate = Self.gate(recorder)
        let sharer = try await gate.enter(.shared, values: Self.values(1), holder: "sharer", limit: .seconds(5))
        let alone = Self.turn(gate, .alone, port: 2, holder: "alone")
        while await gate.queued < 1 { try await Task.sleep(for: .milliseconds(5)) }
        let later = Self.turn(gate, .shared, port: 1, holder: "later")
        while await gate.queued < 2 { try await Task.sleep(for: .milliseconds(5)) }
        let aloneIn = await alone.begins(within: 0.1)
        let laterIn = await later.begins(within: 0.1)
        #expect(!aloneIn && !laterIn)

        await gate.leave(sharer)
        let aloneTicket = try await alone.task.value
        let laterInWithAlone = await later.begins(within: 0.1)
        #expect(!laterInWithAlone)
        #expect(recorder.log == ["1", "cleared", "2"])
        await gate.leave(aloneTicket)
        await gate.leave(try await later.task.value)
        #expect(recorder.log == ["1", "cleared", "2", "cleared", "1", "cleared"])
    }

    @Test("A waiter whose turn doesn't come within its limit fails, naming who held the gate and who waited ahead of it, and leaves the line; a cancelled one leaves it too")
    func limits() async throws {
        let gate = Self.gate(Recorder())
        let holder = try await gate.enter(.alone, values: Self.values(1), holder: "holder", limit: .seconds(5))
        let ahead = Self.turn(gate, .alone, port: 2, holder: "ahead")
        while await gate.queued < 1 { try await Task.sleep(for: .milliseconds(5)) }
        do {
            _ = try await gate.enter(.shared, values: Self.values(3), holder: "late", limit: .milliseconds(200))
            Issue.record("The late sharer got a turn while the holder held the gate.")
        } catch let error as Gate.WaitedTooLong {
            #expect(error.description.hasPrefix("late waited 0.2 seconds to hold PuggleDB’s AWS test hooks shared and didn’t get them."), "\(error)")
            #expect(error.description.contains("They were held by holder, alone.") && error.description.contains("Waiting ahead of it: ahead, alone."),
                    "\(error)")
        }
        #expect(await gate.queued == 1)

        let cancelled = Self.turn(gate, .alone, port: 4, holder: "cancelled")
        while await gate.queued < 2 { try await Task.sleep(for: .milliseconds(5)) }
        cancelled.task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await cancelled.task.value }
        #expect(await gate.queued == 1)

        await gate.leave(holder)
        await gate.leave(try await ahead.task.value)
        #expect(await gate.queued == 0)
    }

    @Test("A sharer asking for other values than the ones shared waits until no one shares them, then shares its own")
    func otherValues() async throws {
        let recorder = Recorder()
        let gate = Self.gate(recorder)
        let first = try await gate.enter(.shared, values: Self.values(1), holder: "first", limit: .seconds(5))
        let other = Self.turn(gate, .shared, port: 2, holder: "other")
        let otherIn = await other.begins(within: 0.1)
        #expect(!otherIn)
        await gate.leave(first)
        await gate.leave(try await other.task.value)
        #expect(recorder.log == ["1", "cleared", "2", "cleared"])
    }

    @Test("Names sharers add to the map they share stay until the last that added each goes, and the map is cleared with the last sharer")
    func addedNames() async throws {
        let recorder = Recorder()
        let gate = Self.gate(recorder)
        let ticket = try await gate.enter(.shared, values: Self.values(1), holder: "sharer", limit: .seconds(5))
        let name = ["lake.puggledb.test": Values.Address(host: "127.0.0.1", port: 5439)]
        try await gate.add(name)
        try await gate.add(name)
        await gate.remove(name)
        await gate.remove(name)
        #expect(recorder.log == ["1", "1+lake.puggledb.test", "1+lake.puggledb.test", "1+lake.puggledb.test", "1"])
        await gate.leave(ticket)
        await #expect(throws: Gate.Nested.self) { try await gate.add(name) }
        #expect(recorder.log.last == "cleared")
    }

    @Test("A test that holds the hooks and asks for them again inside its turn is refused at once rather than waiting behind itself")
    func nested() async throws {
        try await AWSTestHooks.exclusive {
            await #expect(throws: AWSTestHooksGate.Nested.self) { try await AWSTestHooks.withOverrides(hosts: [:]) {} }
            await #expect(throws: AWSTestHooksGate.Nested.self) { try await AWSTestHooks.withShared(aws: nil, hosts: [:]) {} }
            await #expect(throws: AWSTestHooksGate.Nested.self) { try await AWSTestHooks.withSharedHosts([:]) {} }
        }
    }
}
