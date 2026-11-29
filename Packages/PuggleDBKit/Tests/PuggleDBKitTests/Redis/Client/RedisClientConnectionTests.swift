import Foundation
import Testing
@testable import PuggleDBKit

/// Connections of their own: Pub/Sub in RESP2 and RESP3, MONITOR, transactions, SELECT, closing, and losing the
/// connection.
@Suite("Redis client connections", .timeLimit(.minutes(1)))
struct RedisClientConnectionTests {
    private func push(_ elements: String...) -> RedisValue { .push(elements.map { .bulk($0) }) }

    // MARK: Pub/Sub

    @Test("In RESP3, confirmations and messages arrive as pushes while ordinary commands keep working and their replies never mix: catches a push taken for a reply")
    func pubSubRESP3() async throws {
        let server = try await ScriptedRedisServer.start()
        defer { server.stop() }
        let session = try await server.connect()
        let subscriber = try await session.openConnection(database: 0, on: nil, name: "pubsub")
        #expect(subscriber.protocolVersion == .resp3)
        var messages = subscriber.messages().makeAsyncIterator()
        try await subscriber.sendWithoutReply(RedisCommand("SUBSCRIBE", "news", "sport"))
        #expect(try await subscriber.nextMessage(from: &messages) == .push([.bulk("subscribe"), .bulk("news"), .integer(1)]))
        #expect(try await subscriber.nextMessage(from: &messages) == .push([.bulk("subscribe"), .bulk("sport"), .integer(2)]))
        try await subscriber.sendWithoutReply(RedisCommand("PSUBSCRIBE", "n*"))
        #expect(try await subscriber.nextMessage(from: &messages) == .push([.bulk("psubscribe"), .bulk("n*"), .integer(3)]))
        #expect(try await subscriber.send(RedisCommand("SET", "k", "v")) == .ok)
        #expect(try await session.send(RedisCommand("PUBLISH", "news", "hello"), database: 0) == .integer(1))
        #expect(try await subscriber.nextMessage(from: &messages) == push("message", "news", "hello"))
        #expect(try await subscriber.nextMessage(from: &messages) == push("pmessage", "n*", "news", "hello"))
        #expect(try await subscriber.pipeline([RedisCommand("GET", "k"), RedisCommand("PING")]) == [.bulk("v"), .simple("PONG")])
        try await subscriber.sendWithoutReply(RedisCommand("UNSUBSCRIBE"))
        #expect(try await subscriber.nextMessage(from: &messages) == .push([.bulk("unsubscribe"), .bulk("news"), .integer(2)]))
        #expect(try await subscriber.nextMessage(from: &messages) == .push([.bulk("unsubscribe"), .bulk("sport"), .integer(1)]))
        #expect(try await subscriber.send(RedisCommand("ECHO", "still in step")) == .bulk("still in step"))
        await session.disconnect()
    }

    @Test("In RESP2, a subscribed connection's confirmations and messages go to messages() and PING's reply to the caller: catches subscriber-mode arrays taken for replies")
    func pubSubRESP2() async throws {
        let server = try await ScriptedRedisServer.start()
        defer { server.stop() }
        let session = try await server.connect { $0.protocolPreference = .resp2 }
        let subscriber = try await session.openConnection(database: 0, on: nil, name: "pubsub")
        #expect(subscriber.protocolVersion == .resp2)
        var messages = subscriber.messages().makeAsyncIterator()
        try await subscriber.sendWithoutReply(RedisCommand("SUBSCRIBE", "news"))
        // PING sent right behind the subscription: its reply waits for the confirmation, and isn't one.
        #expect(try await subscriber.send(RedisCommand("PING")) == .array([.bulk("pong"), .bulk("")]))
        #expect(try await subscriber.nextMessage(from: &messages) == .array([.bulk("subscribe"), .bulk("news"), .integer(1)]))
        #expect(try await session.send(RedisCommand("PUBLISH", "news", "message"), database: 0) == .integer(1))
        #expect(try await subscriber.nextMessage(from: &messages) == .array([.bulk("message"), .bulk("news"), .bulk("message")]))
        await #expect(throws: RedisError.self) { _ = try await subscriber.send(RedisCommand("GET", "k")) }
        try await subscriber.sendWithoutReply(RedisCommand("UNSUBSCRIBE", "news"))
        #expect(try await subscriber.nextMessage(from: &messages) == .array([.bulk("unsubscribe"), .bulk("news"), .integer(0)]))
        // Out of subscriber mode, arrays are replies again.
        #expect(try await subscriber.send(RedisCommand("ECHO", "back")) == .bulk("back"))
        let listed = try await subscriber.pipeline([RedisCommand("SET", "list", "x"), RedisCommand("UNKNOWNCMD")])
        #expect(listed.first == .ok)
        await session.disconnect()
    }

    @Test("A subscription the server refuses delivers its error to messages() and later replies stay in step: catches the refusal answering the next command")
    func refusedSubscription() async throws {
        let server = try await ScriptedRedisServer.start { settings in
            settings.respond = { command, _ in
                command.name == "SUBSCRIBE" && command.arguments.last == Data("secret".utf8)
                    ? .value(.error(RedisError(message: "NOPERM User alice has no permissions to access the 'secret' channel"))) : nil
            }
        }
        defer { server.stop() }
        for preference in [RedisProtocolPreference.resp2, .resp3] {
            let session = try await server.connect { $0.protocolPreference = preference }
            let connection = try await session.openConnection(database: 0, on: nil, name: "pubsub")
            var messages = connection.messages().makeAsyncIterator()
            try await connection.sendWithoutReply(RedisCommand("SUBSCRIBE", "secret"))
            #expect(try await connection.send(RedisCommand("ECHO", "next")) == .bulk("next"))
            #expect(try await connection.nextMessage(from: &messages) == .error(RedisError(message: "NOPERM User alice has no permissions to access the 'secret' channel")))
            await session.disconnect()
        }
    }

    @Test("Unsolicited pushes arriving while a pipeline waits never take a reply's place: catches pushes interleaved with replies")
    func pushesBetweenReplies() async throws {
        let server = try await ScriptedRedisServer.start { settings in
            settings.respond = { command, client in
                guard command.name == "ECHO" else { return nil }
                client.write(.push([.bulk("invalidate"), .array([.bulk("k")])]))
                return nil
            }
        }
        defer { server.stop() }
        let session = try await server.connect()
        let connection = try await session.openConnection(database: 0, on: nil, name: "tracking")
        var messages = connection.messages().makeAsyncIterator()
        let replies = try await connection.pipeline([RedisCommand("ECHO", "1"), RedisCommand("ECHO", "2"), RedisCommand("ECHO", "3")])
        #expect(replies == [.bulk("1"), .bulk("2"), .bulk("3")])
        for _ in 0..<3 {
            #expect(try await connection.nextMessage(from: &messages) == .push([.bulk("invalidate"), .array([.bulk("k")])]))
        }
        // A pooled connection has nobody listening, and its replies stay in step too.
        #expect(try await session.pipeline([RedisCommand("ECHO", "a"), RedisCommand("ECHO", "b")], database: 0) == [.bulk("a"), .bulk("b")])
        await session.disconnect()
    }

    // MARK: MONITOR

    @Test("MONITOR's +OK and then its lines arrive in messages(), and the connection runs nothing else: catches monitor lines taken for replies")
    func monitor() async throws {
        let server = try await ScriptedRedisServer.start()
        defer { server.stop() }
        let session = try await server.connect()
        let monitor = try await session.openConnection(database: 0, on: nil, name: "profiler")
        var lines = monitor.messages().makeAsyncIterator()
        try await monitor.sendWithoutReply(RedisCommand("MONITOR"))
        #expect(try await monitor.nextMessage(from: &lines) == .ok)
        _ = try await session.send(RedisCommand("SET", "watched", "1"), database: 0)
        var seen: [String] = []
        while !seen.contains(where: { $0.hasSuffix("\"SET\" \"watched\" \"1\"") }), let line = try await monitor.nextMessage(from: &lines) {
            seen.append(line.string ?? "")
        }
        await #expect(throws: DatabaseError.invalidWrite(message: "This connection is running MONITOR, so it can’t run other commands. Close it, or use another connection.")) {
            _ = try await monitor.send(RedisCommand("PING"))
        }
        await monitor.close()
        #expect(try await monitor.nextMessage(from: &lines) == nil)
        await session.disconnect()
    }

    @Test("Commands meant for messages() are refused by send, and ordinary ones by sendWithoutReply: catches a subscription whose confirmations are taken for replies")
    func wrongWay() async throws {
        let server = try await ScriptedRedisServer.start()
        defer { server.stop() }
        let session = try await server.connect()
        let connection = try await session.openConnection(database: 0, on: nil, name: "cli")
        let subscribe = await #expect(throws: DatabaseError.self) { _ = try await connection.send(RedisCommand("SUBSCRIBE", "news")) }
        #expect(subscribe?.errorDescription == "SUBSCRIBE’s replies arrive as messages instead of one answer, so it can’t run as an ordinary command. It needs a connection that listens for messages.")
        let get = await #expect(throws: DatabaseError.self) { try await connection.sendWithoutReply(RedisCommand("GET", "k")) }
        #expect(get?.errorDescription == "Only SUBSCRIBE, PSUBSCRIBE, SSUBSCRIBE, their UNSUBSCRIBEs and MONITOR are sent without waiting for a reply; GET has a reply of its own.")
        #expect(try await connection.send(RedisCommand("PING")) == .simple("PONG"))
        await session.disconnect()
    }

    // MARK: Transactions and databases

    @Test("MULTI, EXEC and WATCH run in order, SELECT changes the database, in a transaction once EXEC runs it: catches the database out of step")
    func transactionsAndSelect() async throws {
        let server = try await ScriptedRedisServer.start()
        defer { server.stop() }
        let session = try await server.connect()
        let connection = try await session.openConnection(database: 1, on: nil, name: "workbench")
        #expect(await connection.database == 1)
        #expect(try await connection.send(RedisCommand("SELECT", "4")) == .ok)
        #expect(await connection.database == 4)
        #expect(try await connection.send(RedisCommand("WATCH", "k")) == .ok)
        #expect(try await connection.send(RedisCommand("MULTI")) == .ok)
        #expect(try await connection.send(RedisCommand("SET", "k", "v")) == .simple("QUEUED"))
        #expect(try await connection.send(RedisCommand("SELECT", "6")) == .simple("QUEUED"))
        #expect(await connection.database == 4)
        #expect(try await connection.send(RedisCommand("EXEC")) == .array([.ok, .ok]))
        #expect(await connection.database == 6)
        #expect(server.value(Data("k".utf8), database: 4) == Data("v".utf8))
        await #expect(throws: RedisError(message: "ERR DB index is out of range")) { _ = try await connection.send(RedisCommand("SELECT", "99")) }
        #expect(await connection.database == 6)
        #expect(try await connection.send(RedisCommand("RESET")) == .simple("RESET"))
        #expect(await connection.database == 0)
        await session.disconnect()
    }

    // MARK: Ending

    @Test("Closing finishes messages(); a lost connection finishes it with the error; disconnecting closes what's left: catches listeners left waiting forever")
    func ending() async throws {
        let server = try await ScriptedRedisServer.start()
        defer { server.stop() }
        let session = try await server.connect()
        let closed = try await session.openConnection(database: 0, on: nil, name: "one")
        var closedMessages = closed.messages().makeAsyncIterator()
        await closed.close()
        #expect(closed.isClosed)
        #expect(try await closed.nextMessage(from: &closedMessages) == nil)
        await #expect(throws: DatabaseError.connection(message: "The connection to 127.0.0.1:\(server.port) was closed.")) {
            _ = try await closed.send(RedisCommand("PING"))
        }

        let lost = try await session.openConnection(database: 0, on: nil, name: "two")
        var lostMessages = lost.messages().makeAsyncIterator()
        _ = try await lost.send(RedisCommand("PING"))
        await server.dropConnections()
        await #expect(throws: DatabaseError.connection(message: "127.0.0.1:\(server.port) closed the connection.")) {
            _ = try await lost.nextMessage(from: &lostMessages)
        }
        #expect(lost.isClosed)

        let leftOver = try await session.openConnection(database: 0, on: nil, name: "three")
        await session.disconnect()
        #expect(leftOver.isClosed)
        await #expect(throws: CancellationError.self) { _ = try await session.openConnection(database: 0, on: nil, name: "late") }
    }

    @Test("Cancelling a command on a connection of its own closes it: catches the Workbench's Stop leaving a reply in flight")
    func cancel() async throws {
        let server = try await ScriptedRedisServer.start { settings in
            settings.respond = { command, _ in command.name == "BLPOP" ? .silence : nil }
        }
        defer { server.stop() }
        let session = try await server.connect()
        let connection = try await session.openConnection(database: 0, on: nil, name: "cli")
        let task = Task { try await connection.send(RedisCommand("BLPOP", "queue", "0")) }
        try await Task.sleep(for: .milliseconds(200))
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(connection.isClosed)
        await session.disconnect()
    }
}
