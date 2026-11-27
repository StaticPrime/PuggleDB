import Foundation
import Testing
@testable import PuggleDBKit

/// How runs fail: syntax errors before anything runs, errors with the line they happened on, the server's codes,
/// read-only refusals, and confirmations the app answers no to.
@Suite("Shell errors and confirmations", .timeLimit(.minutes(1)))
struct ShellErrorTests {
    private static func stored(_ server: InMemoryMongoServer, _ collection: String) async -> [BSONDocument] {
        await server.snapshot().first { $0.name == "shop" }?.collections.first { $0.name == collection }?.documents ?? []
    }

    // MARK: Syntax

    @Test("A syntax error anywhere fails the run before any statement runs, at its line and column: catches half a script running")
    func syntaxBeforeRunning() async throws {
        let server = try ShellTest.server()
        try await ShellTest.withShell(server) { (shell, _) async throws in
            let run = await ShellTest.run(shell, "db.log.insertOne({ step: 1 })\nprint(\"never\")\nvar total = 1 +* 2")
            #expect(run.started.isEmpty)
            #expect(run.outputs.isEmpty)
            #expect(run.failure == ShellError(kind: .syntax, message: "Unexpected token '*'", line: 3, column: 16))
            #expect(run.failedStatement?.text == "var total = 1 +* 2")
            #expect(run.interrupted == false)
        }
        #expect(await Self.stored(server, "log").isEmpty)
    }

    @Test("Syntax error columns count from the line's start, for statements that start mid-line and lines inside long statements")
    func syntaxColumns() async throws {
        let server = try ShellTest.server()
        try await ShellTest.withShell(server) { (shell, _) async throws in
            #expect(await ShellTest.run(shell, "var a = 1; a b").failure == ShellError(kind: .syntax, message: "Unexpected identifier 'b'", line: 1, column: 14))
            let nested = await ShellTest.run(shell, "db.orders.find({\n  status: \"a\"\n  total: 1\n})")
            #expect(nested.failure == ShellError(kind: .syntax, message: "Unexpected identifier 'total'. Expected '}' to end an object literal.", line: 3, column: 3))
            let unfinished = await ShellTest.run(shell, "print(1)\ndb.orders.find({ a: 1 ")
            #expect(unfinished.failure?.kind == .syntax)
            #expect(unfinished.failure?.line == 2)
            #expect(unfinished.failure?.column == 22)
            #expect(unfinished.started.isEmpty)
        }
    }

    @Test("A top-level await, as scripts for the MongoDB shell use it, runs: the shell's calls return their results directly")
    func topLevelAwait() async throws {
        let server = try ShellTest.server(["orders": ["{ _id: 1 }"]])
        try await ShellTest.withShell(server) { (shell, _) async throws in
            let run = await ShellTest.run(shell, "const order = await db.orders.findOne()\nawait db.orders.countDocuments() + order._id")
            #expect(try run.value() == "2")
            // Inside an async function, await is JavaScript's own.
            #expect(try await ShellTest.run(shell, "async function f() { return await 1 }\ntypeof f").value() == "function")
            // Anything else wrong is still a syntax error, where the original text has it.
            let broken = await ShellTest.run(shell, "await db.orders.find(")
            #expect(broken.failure?.kind == .syntax)
        }
    }

    // MARK: Runtime

    @Test("A runtime error stops the run at its statement and reports the line where it happened, inside functions too")
    func runtimeErrors() async throws {
        let server = try ShellTest.server()
        try await ShellTest.withShell(server) { (shell, _) async throws in
            let run = await ShellTest.run(shell, """
                print("before")
                function total(order) {
                  return order.items.length
                }
                total({})
                print("after")
                """)
            #expect(run.outputs == ["before"])
            #expect(run.failure == ShellError(kind: .runtime, message: "TypeError: undefined is not an object (evaluating 'order.items.length')", line: 3, column: 21))
            #expect(run.failedStatement?.text == "total({})")
            let missing = await ShellTest.run(shell, "\n\n  nothing.here")
            #expect(missing.failure == ShellError(kind: .runtime, message: "ReferenceError: Can't find variable: nothing", line: 3, column: 10))
            let thrown = await ShellTest.run(shell, "throw new Error(\"stop here\")")
            #expect(thrown.failure?.message == "Error: stop here")
            #expect(await ShellTest.run(shell, "throw \"plain\"").failure?.message == "Uncaught plain")
            let usage = await ShellTest.run(shell, "db.orders.find(\"text\")")
            #expect(usage.failure == ShellError(kind: .runtime, message: "find() needs a document as its filter, like { status: \"shipped\" }", line: 1, column: 15))
        }
    }

    // MARK: Server errors

    @Test("Server errors keep MongoDB's code and message, and scripts can catch them as MongoServerError")
    func serverErrors() async throws {
        let server = try ShellTest.server(["orders": ["{ _id: 1 }"]])
        try await ShellTest.withShell(server) { (shell, _) async throws in
            let unknown = await ShellTest.run(shell, "db.runCommand({ frobnicate: 1 })")
            #expect(unknown.failure == ShellError(kind: .server, message: "(59) no such command: 'frobnicate'", line: 1, column: 14))
            let badOperator = await ShellTest.run(shell, "db.orders.find({ a: { $bad: 1 } }).toArray()")
            #expect(badOperator.failure?.kind == .server)
            #expect(badOperator.failure?.message == "(2) unknown operator: $bad")
            let caught = await ShellTest.run(shell, """
                try { db.runCommand({ frobnicate: 1 }) } catch (e) { print(e instanceof MongoServerError, e.name, e.code, e.codeName, e.errmsg) }
                """)
            #expect(caught.outputs == ["true MongoServerError 59 CommandNotFound no such command: 'frobnicate'"])
        }
    }

    // MARK: Read-only

    @Test("A read-only connection refuses writes with a plain message, before sending and without asking: catches a write prompt on read-only data")
    func readOnly() async throws {
        let server = try ShellTest.server(["orders": ["{ _id: 1 }"]])
        let log = ConfirmationLog(answer: true)
        try await ShellTest.withShell(server, readOnly: true, options: log.options) { (shell, _) async throws in
            let message = "This connection is read-only. PuggleDB never writes to a read-only connection."
            for script in ["db.orders.insertOne({ _id: 2 })", "db.orders.deleteMany({})", "db.orders.drop()", "db.runCommand({ drop: \"orders\" })",
                           "db.orders.createIndex({ a: 1 })", "db.orders.updateOne({ _id: 1 }, { $set: { a: 1 } })", "db.dropDatabase()"] {
                let run = await ShellTest.run(shell, script)
                #expect(run.failure?.kind == .readOnly, "\(script)")
                #expect(run.failure?.message == message, "\(script)")
            }
            // Reads work.
            #expect(try await ShellTest.run(shell, "db.orders.find().toArray()").documents() == [["_id": .int32(1)]])
            let caught = await ShellTest.run(shell, "try { db.orders.insertOne({}) } catch (e) { e.name }")
            #expect(try caught.value() == "MongoReadOnlyError")
        }
        #expect(log.asked.isEmpty)
        #expect(await Self.stored(server, "orders") == [["_id": .int32(1)]])
    }

    // MARK: Confirmations

    @Test("Writes that change or delete data ask first, saying what they'd change; a no cancels them unsent")
    func confirmationsRefused() async throws {
        let server = try ShellTest.server(["orders": ["{ _id: 1, status: \"old\" }", "{ _id: 2 }"]])
        let log = ConfirmationLog(answer: false)
        try await ShellTest.withShell(server, options: log.options) { (shell, _) async throws in
            let scripts = [
                "db.orders.updateOne({ _id: 1 }, { $set: { a: 1 } })", "db.orders.updateMany({}, { $set: { a: 1 } })",
                "db.orders.replaceOne({ status: \"old\" }, { a: 1 })", "db.orders.deleteOne({ _id: 1 })", "db.orders.deleteMany({ status: \"old\" })",
                "db.orders.findOneAndDelete({ _id: 2 })", "db.orders.findOneAndUpdate({ _id: 2 }, { $set: { a: 1 } })",
                "db.orders.drop()", "db.dropDatabase()", "db.orders.dropIndex(\"a_1\")", "db.orders.dropIndexes()",
                "db.orders.renameCollection(\"archive\")", "db.orders.bulkWrite([{ insertOne: { document: {} } }, { deleteOne: { filter: { _id: 1 } } }])",
            ]
            for script in scripts {
                let run = await ShellTest.run(shell, script)
                #expect(run.failure?.kind == .runtime, "\(script)")
                #expect(run.failure?.message == "Cancelled", "\(script)")
            }
            // Inserts and reads don't ask.
            #expect(await ShellTest.run(shell, "db.other.insertOne({ _id: 1 }); db.orders.countDocuments()").failure == nil)
            let caught = await ShellTest.run(shell, "try { db.orders.deleteMany({}) } catch (e) { e.message }")
            #expect(try caught.value() == "Cancelled")
        }
        #expect(log.asked.map(\.title) == [
            "Update a document?", "Update documents?", "Replace a document?", "Delete a document?", "Delete documents?", "Delete a document?",
            "Update a document?", "Drop collection “orders”?", "Drop database “shop”?", "Drop index “a_1”?", "Drop indexes?",
            "Rename collection “orders”?", "Run bulk write?", "Delete documents?",
        ])
        #expect(log.asked.map(\.detail) == [
            "The first document in shop.orders that matches { _id: 1 } will be updated.",
            "Every document in shop.orders will be updated.",
            "The first document in shop.orders that matches { status: \"old\" } will be replaced.",
            "The first document in shop.orders that matches { _id: 1 } will be deleted.",
            "Every document in shop.orders that matches { status: \"old\" } will be deleted.",
            "The first document in shop.orders that matches { _id: 2 } will be deleted.",
            "The first document in shop.orders that matches { _id: 2 } will be updated.",
            "shop.orders and its indexes will be deleted.",
            "Every collection in shop will be deleted.",
            "The index will be dropped from shop.orders.",
            "Every index of shop.orders except _id_ will be dropped.",
            "shop.orders will be renamed to shop.archive.",
            "2 operations on shop.orders: 1 insert, 1 delete.",
            "Every document in shop.orders will be deleted.",
        ])
        #expect(await Self.stored(server, "orders") == [["_id": .int32(1), "status": .string("old")], ["_id": .int32(2)]])
    }

    @Test("A yes lets the write go ahead")
    func confirmationsAccepted() async throws {
        let server = try ShellTest.server(["orders": ["{ _id: 1 }", "{ _id: 2 }"]])
        let log = ConfirmationLog(answer: true)
        try await ShellTest.withShell(server, options: log.options) { (shell, _) async throws in
            #expect(try await ShellTest.run(shell, "db.orders.deleteOne({ _id: 1 })").value() == "{ acknowledged: true, deletedCount: 1 }")
        }
        #expect(log.asked.count == 1)
        #expect(await Self.stored(server, "orders") == [["_id": .int32(2)]])
    }

    // MARK: Stopping

    @Test("exit and quit() end the run quietly; nothing after them runs")
    func exit() async throws {
        let server = try ShellTest.server()
        try await ShellTest.withShell(server) { (shell, _) async throws in
            let run = await ShellTest.run(shell, "print(1)\nexit\nprint(2)")
            #expect(run.outputs == ["1"])
            #expect(run.failure == nil)
            #expect(run.interrupted == false)
            let quit = await ShellTest.run(shell, "print(1); quit(); print(2)")
            #expect(quit.outputs == ["1"])
            #expect(quit.failure == nil)
        }
    }

    @Test("File and process functions fail with a clear sentence: the app is sandboxed")
    func unavailable() async throws {
        let server = try ShellTest.server()
        try await ShellTest.withShell(server) { (shell, _) async throws in
            #expect(await ShellTest.run(shell, "load(\"setup.js\")").failure?.message == "load() isn't available in PuggleDB's shell: the app can't read or write files")
            #expect(await ShellTest.run(shell, "require(\"fs\")").failure?.message == "require() isn't available in PuggleDB's shell: the app can't read or write files")
            #expect(await ShellTest.run(shell, "cat(\"x\")").failure?.message == "cat() isn't available in PuggleDB's shell: the app can't read or write files")
            #expect(await ShellTest.run(shell, "Mongo(\"mongodb://x\")").failure?.message == "Mongo() isn't available in PuggleDB's shell: open another connection from the sidebar instead")
        }
    }
}
