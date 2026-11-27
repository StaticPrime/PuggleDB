import Foundation
import Testing
@testable import PuggleDBKit

/// Stopping runs, running them one at a time, restarting and closing the shell.
@Suite("Shell interrupts and lifecycle", .timeLimit(.minutes(1)))
struct ShellLifecycleTests {
    /// A run collected in the background, so the test can act while it's going.
    private final class Recorder: Sendable {
        private let events = LockedValue<[ShellEvent]>([])
        let task: Task<ShellRun, Never>

        init(_ stream: AsyncStream<ShellEvent>) {
            let events = events
            task = Task {
                var all: [ShellEvent] = []
                for await event in stream {
                    all.append(event)
                    events.withLock { $0.append(event) }
                }
                return ShellRun(events: all)
            }
        }

        /// Waits until a statement with this text has started.
        func waitForStart(of text: String) async throws -> Bool {
            try await Live.eventually(within: .seconds(10)) {
                self.events.value.contains { event in
                    if case .started(let statement) = event { statement.text == text } else { false }
                }
            }
        }

        var hasFinished: Bool {
            events.value.contains { if case .finished = $0 { true } else { false } }
        }
    }

    /// Runs `script`, interrupts it once `statement` has been running for a moment, and returns the run and how long
    /// it took to stop.
    private static func interrupt(_ shell: MongoShell, _ script: String, at statement: String) async throws -> (ShellRun, Duration) {
        let recorder = Recorder(shell.run(script))
        #expect(try await recorder.waitForStart(of: statement))
        try await Task.sleep(for: .milliseconds(200))
        #expect(!recorder.hasFinished)
        let clock = ContinuousClock()
        let start = clock.now
        shell.interrupt()
        let run = await recorder.task.value
        return (run, start.duration(to: clock.now))
    }

    @Test("Interrupting stops a while (true) loop, and the shell carries on with its variables", .enabled(if: MongoShell.canInterruptLoops))
    func infiniteLoop() async throws {
        let server = try ShellTest.server()
        try await ShellTest.withShell(server) { (shell, _) async throws in
            let (run, stopping) = try await Self.interrupt(shell, "var n = 0\nwhile (true) { n++ }\nprint(\"after\")", at: "while (true) { n++ }")
            #expect(stopping < .seconds(2))
            #expect(run.interrupted == true)
            #expect(run.failure?.kind == .interrupted)
            #expect(run.failedStatement?.text == "while (true) { n++ }")
            #expect(run.outputs.isEmpty)
            #expect(try await ShellTest.run(shell, "n > 0").value() == "true")
        }
    }

    @Test("A loop that catches every error still stops: the interrupt can't be caught", .enabled(if: MongoShell.canInterruptLoops))
    func uncatchable() async throws {
        let server = try ShellTest.server()
        try await ShellTest.withShell(server) { (shell, _) async throws in
            let script = "while (true) { try { sleep(10000) } catch (e) {} }"
            let (run, stopping) = try await Self.interrupt(shell, script, at: script)
            #expect(stopping < .seconds(2))
            #expect(run.interrupted == true)
        }
    }

    @Test("Interrupting wakes a long sleep at once")
    func longSleep() async throws {
        let server = try ShellTest.server()
        try await ShellTest.withShell(server) { (shell, _) async throws in
            let (run, stopping) = try await Self.interrupt(shell, "sleep(60000)\nprint(\"after\")", at: "sleep(60000)")
            #expect(stopping < .seconds(1))
            #expect(run.failure == ShellError(kind: .interrupted, message: "The run was stopped."))
            #expect(run.interrupted == true)
            #expect(run.outputs.isEmpty)
        }
    }

    @Test("Interrupting cancels the database call in flight: catches a run that waits out a slow query")
    func databaseCall() async throws {
        let server = ScriptedServer()
        await server.state.setDocuments([["_id": .int32(1)]], in: "shop.orders")
        await server.state.delay("find", by: .seconds(30))
        try await ShellTest.withShell(server) { (shell, _) async throws in
            let (run, stopping) = try await Self.interrupt(shell, "db.orders.find().toArray()", at: "db.orders.find().toArray()")
            #expect(stopping < .seconds(2))
            #expect(run.interrupted == true)
            #expect(run.failure?.kind == .interrupted)
            #expect(await !server.state.receivedCommands(named: "find").isEmpty)
            await server.state.delay("find", by: .zero)
            #expect(try await ShellTest.run(shell, "db.orders.find().toArray()").documents() == [["_id": .int32(1)]])
        }
    }

    @Test("Interrupting doesn't wait for a confirmation that's still being asked: catches a stuck shell behind an open dialog")
    func pendingConfirmation() async throws {
        let server = try ShellTest.server(["orders": ["{ _id: 1 }"]])
        // Answers after 10 seconds whatever happens, as a dialog nobody has answered would.
        let options = MongoShell.Options(confirm: { _ in
            await withCheckedContinuation { continuation in
                DispatchQueue.global().asyncAfter(deadline: .now() + 10) { continuation.resume(returning: true) }
            }
        })
        try await ShellTest.withShell(server, options: options) { (shell, _) async throws in
            let script = "db.orders.deleteMany({})"
            let (run, stopping) = try await Self.interrupt(shell, script, at: script)
            #expect(stopping < .seconds(3))
            #expect(run.failure?.kind == .interrupted)
        }
        #expect(await server.snapshot().first?.collections.first?.documents.count == 1)
    }

    @Test("Runs wait their turn: a second run starts after the first finishes")
    func serialized() async throws {
        let server = try ShellTest.server()
        try await ShellTest.withShell(server) { (shell, _) async throws in
            let first = Recorder(shell.run("sleep(300); print(\"first\")"))
            let second = Recorder(shell.run("print(\"second\")"))
            let firstRun = await first.task.value
            let secondRun = await second.task.value
            #expect(firstRun.outputs == ["first"])
            #expect(secondRun.outputs == ["second"])
            guard case .finished(let elapsed, _)? = firstRun.events.last else { Issue.record("No finish"); return }
            #expect(elapsed >= .milliseconds(300))
        }
    }

    @Test("Interrupting stops the runs waiting their turn too; a run started after it goes ahead")
    func interruptQueued() async throws {
        let server = try ShellTest.server()
        try await ShellTest.withShell(server) { (shell, _) async throws in
            let first = Recorder(shell.run("sleep(60000)"))
            let queued = Recorder(shell.run("print(\"queued\")"))
            #expect(try await first.waitForStart(of: "sleep(60000)"))
            shell.interrupt()
            let queuedRun = await queued.task.value
            #expect(queuedRun.started.isEmpty)
            #expect(queuedRun.failure?.kind == .interrupted)
            #expect(queuedRun.interrupted == true)
            #expect(await first.task.value.interrupted == true)
            #expect(await ShellTest.run(shell, "print(\"later\")").outputs == ["later"])
        }
    }

    @Test("Cancelling the run's stream stops the run")
    func cancelledStream() async throws {
        let server = try ShellTest.server()
        try await ShellTest.withShell(server) { (shell, _) async throws in
            let clock = ContinuousClock()
            let start = clock.now
            let consumer = Task {
                for await _ in shell.run("sleep(60000)") {}
            }
            try await Task.sleep(for: .milliseconds(200))
            consumer.cancel()
            await consumer.value
            // The next run doesn't wait for the 60 seconds.
            #expect(await ShellTest.run(shell, "1").results.count == 1)
            #expect(start.duration(to: clock.now) < .seconds(5))
        }
    }

    @Test("Restart throws away the variables and cursors but stays on the current database")
    func restart() async throws {
        let server = try ShellTest.server(["orders": (0..<50).map { "{ _id: \($0) }" }])
        try await ShellTest.withShell(server, database: "test") { (shell, _) async throws in
            _ = await ShellTest.run(shell, "use shop\nvar kept = 1\nvar c = db.orders.find().batchSize(5); c.next()")
            #expect(await server.cursors.count == 1)
            shell.restart()
            let after = await ShellTest.run(shell, "kept")
            #expect(after.failure?.message == "ReferenceError: Can't find variable: kept")
            #expect(try await ShellTest.run(shell, "db.getName()").value() == "shop")
            #expect(shell.database == "shop")
            #expect(try await Live.eventually(within: .seconds(5)) { await server.cursors.isEmpty })
        }
    }

    @Test("Running a script again doesn't fail on its own let and const declarations")
    func rerunDeclarations() async throws {
        let server = try ShellTest.server()
        try await ShellTest.withShell(server) { (shell, _) async throws in
            let script = "const limit = 5\nlet { a, b } = { a: 1, b: 2 }\nlimit + a + b"
            #expect(try await ShellTest.run(shell, script).value() == "8")
            #expect(try await ShellTest.run(shell, script).value() == "8")
        }
    }

    @Test("Deep recursion fails with a RangeError instead of crashing the app")
    func deepRecursion() async throws {
        let server = try ShellTest.server()
        try await ShellTest.withShell(server) { (shell, _) async throws in
            let run = await ShellTest.run(shell, "function down(n) { return n === 0 ? 0 : down(n - 1) + 1 }\ndown(1e7)")
            #expect(run.failure?.message == "RangeError: Maximum call stack size exceeded.")
            #expect(try await ShellTest.run(shell, "down(5000)").value() == "5000")
        }
    }

    @Test("Closing kills the cursors scripts left open; a closed shell refuses runs")
    func close() async throws {
        let server = try ShellTest.server(["orders": (0..<50).map { "{ _id: \($0) }" }])
        let session = try await ShellTest.session(server)
        let shell = MongoShell(session: session, database: "shop")
        _ = await ShellTest.run(shell, "var c = db.orders.find().batchSize(5); c.next()")
        #expect(await server.cursors.count == 1)
        await shell.close()
        #expect(await server.cursors.isEmpty)
        let run = await ShellTest.run(shell, "1")
        #expect(run.failure == ShellError(kind: .runtime, message: "The shell is closed."))
        #expect(run.interrupted == false)
        await shell.close()
        await session.disconnect()
    }
}
