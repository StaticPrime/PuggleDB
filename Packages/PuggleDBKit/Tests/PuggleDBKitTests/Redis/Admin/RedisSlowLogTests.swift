import Foundation
import Testing
@testable import PuggleDBKit

/// The Slow Log: entries from every primary merged by time, clearing it, and its settings read and changed on every
/// primary, with the replies captured from Redis 8.12 and 6.2.
@Suite("Redis slow log", .timeLimit(.minutes(1)))
struct RedisSlowLogTests {
    private static let node = RedisNode(host: "127.0.0.1", port: 6379)

    // MARK: Reading entries

    @Test("Redis 8.12’s entries read with the client, the argument count and the CPU estimate, and cut arguments say so: catches the client columns dropped")
    func redis8Entries() throws {
        let entries = try RedisSlowLog.parse(RedisToolsFixtures.redis8SlowLog, node: Self.node)
        #expect(entries.count == 5)
        let get = entries[0]
        #expect(get.entryID == 5)
        #expect(get.time == Date(timeIntervalSince1970: 1_795_886_046))
        #expect(get.duration == 2)
        #expect(get.arguments == [Data("GET".utf8), Data("greeting".utf8)])
        #expect(get.commandName == "GET")
        #expect(get.clientAddress == "172.17.0.1:59890")
        #expect(get.clientName == "pug-app")
        #expect(get.argumentCount == 2)
        #expect(get.cpuTime == nil, "0 means it wasn’t measured")
        #expect(get.node == Self.node)
        #expect(get.id == "127.0.0.1:6379/5")

        let push = try #require(entries.first { $0.commandName == "RPUSH" })
        #expect(push.arguments.count == 32)
        #expect(push.isArgumentListCut)
        #expect(push.argumentCount == 42)
        #expect(String(decoding: push.arguments.last!, as: UTF8.self) == "... (11 more arguments)")

        let set = try #require(entries.first { $0.commandName == "SET" })
        #expect(String(decoding: set.arguments[2], as: UTF8.self).hasSuffix("... (72 more bytes)"))
        #expect(!set.isArgumentListCut)

        let reset = try #require(entries.last)
        #expect(reset.clientName == nil, "an empty name is no name")
    }

    @Test("Redis 6.2’s six-field entries and RESP3 replies read too")
    func otherVersions() throws {
        let old = try RedisSlowLog.parse(RedisToolsFixtures.redis62SlowLog, node: Self.node)
        #expect(!old.isEmpty)
        #expect(old.allSatisfy { $0.argumentCount == nil && $0.cpuTime == nil && $0.clientAddress != nil })
        let resp3 = try RedisSlowLog.parse(RedisToolsFixtures.redis8SlowLogRESP3, node: Self.node)
        #expect(resp3.count == 3)
        #expect(resp3[0].clientName == "pug-app")
        let fourFields = try RedisSlowLog.parse(.array([.array([.integer(1), .integer(1_700_000_000), .integer(15), .strings("PING")])]), node: Self.node)
        #expect(fourFields.first?.clientAddress == nil)
        #expect(throws: DatabaseError.self) { try RedisSlowLog.parse(.array([.array([.integer(1)])]), node: Self.node) }
    }

    @Test("Commands show quoted where they need it, the server’s note about left-out arguments as it is, and long lines cut with an ellipsis")
    func displayText() throws {
        let entries = try RedisSlowLog.parse(RedisToolsFixtures.redis8SlowLog, node: Self.node)
        let push = try #require(entries.first { $0.commandName == "RPUSH" })
        #expect(push.commandText().hasSuffix("27 28 ... (11 more arguments)"))
        let entry = RedisSlowLogEntry(entryID: 1, time: Date(), duration: 1, arguments: [Data("SET".utf8), Data("a key".utf8), Data([0x00, 0xFF])], node: Self.node)
        #expect(entry.commandText() == #"SET "a key" "\x00\xff""#)
        #expect(entry.commandText(limit: 8) == "SET \"a …")
        #expect(entry.commandText(limit: 8).count == 8)
    }

    @Test("Every primary’s log is read and merged newest first, then by node, then newest entry: catches cluster entries shown node after node")
    func clusterMerged() async throws {
        let session = RedisToolsTesting.clusterSession { command, _, node in
            guard command.description == "SLOWLOG GET 50", let node else { return RedisToolsTesting.unscripted(command) }
            let offset: Int64 = node == RedisToolsTesting.primary1 ? 0 : (node == RedisToolsTesting.primary2 ? 1 : 2)
            return .array([
                .array([.integer(2), .integer(1_700_000_010 + offset), .integer(100), .strings("GET", "a"), .bulk("10.0.0.1:1"), .bulk("")]),
                .array([.integer(1), .integer(1_700_000_000), .integer(50), .strings("SET", "a", "1"), .bulk("10.0.0.1:1"), .bulk("")]),
            ])
        }
        let result = try await RedisSlowLog.entries(session: session)
        #expect(result.problems.isEmpty)
        #expect(result.entries.count == 6)
        #expect(result.entries.map(\.node) == [RedisToolsTesting.primary3, RedisToolsTesting.primary2, RedisToolsTesting.primary1,
                                               RedisToolsTesting.primary1, RedisToolsTesting.primary2, RedisToolsTesting.primary3])
        #expect(result.oldest == Date(timeIntervalSince1970: 1_700_000_000))
        #expect(Set(session.sent.compactMap(\.node)) == Set(RedisToolsTesting.primaries), "replicas aren’t asked unless wanted")
    }

    @Test("Counts ask for that many entries, All for every entry, and replicas only when wanted", arguments: [
        (RedisSlowLogCount.ten, "SLOWLOG GET 10"), (.twentyFive, "SLOWLOG GET 25"), (.fifty, "SLOWLOG GET 50"), (.hundred, "SLOWLOG GET 100"),
        (.all, "SLOWLOG GET -1"),
    ])
    func counts(_ count: RedisSlowLogCount, _ line: String) async throws {
        let session = RedisToolsTesting.clusterSession { _, _, _ in .array([]) }
        _ = try await RedisSlowLog.entries(count: count, includeReplicas: true, session: session)
        #expect(session.sentLines == Array(repeating: line, count: 6))
        #expect(RedisSlowLogCount.defaultCount == .fifty)
        #expect(RedisSlowLogCount.all.displayName == "All")
    }

    @Test("A node that refuses is listed while the others’ entries show, and when every node refuses the error is thrown: catches a NOPERM shown as an empty log")
    func refusals() async throws {
        let partly = RedisToolsTesting.clusterSession { command, _, node in
            node == RedisToolsTesting.primary2 ? RedisToolsFixtures.redis8NoPermSlowLog : RedisToolsFixtures.redis8SlowLogRESP3
        }
        let result = try await RedisSlowLog.entries(session: partly)
        #expect(result.entries.count == 6)
        #expect(result.problems.map(\.node) == [RedisToolsTesting.primary2])
        #expect(result.problems.first?.isPermissionDenied == true)

        let refused = RedisToolsTesting.standalone { _, _, _ in RedisToolsFixtures.redis8NoPermSlowLog }
        await #expect(throws: RedisError.self) { _ = try await RedisSlowLog.entries(session: refused) }
    }

    @Test("The length adds up every primary’s")
    func length() async throws {
        let session = RedisToolsTesting.clusterSession { _, _, _ in RedisToolsFixtures.redis8SlowLogLength }
        let length = try await RedisSlowLog.length(session: session)
        #expect(length == 3 * Int(RedisToolsFixtures.redis8SlowLogLength.int!))
    }

    // MARK: Clearing

    @Test("Clearing goes to every primary, or to the node chosen, and a read-only connection refuses before sending anything")
    func reset() async throws {
        let session = RedisToolsTesting.clusterSession { _, _, _ in .ok }
        #expect(try await RedisSlowLog.reset(session: session).isEmpty)
        #expect(session.sentLines == Array(repeating: "SLOWLOG RESET", count: 3))

        try await RedisSlowLog.reset(on: RedisToolsTesting.replica4, session: session)
        #expect(session.sent.last?.node == RedisToolsTesting.replica4)

        let readOnly = RedisToolsTesting.clusterSession(profile: RedisToolsTesting.readOnlyProfile) { _, _, _ in .ok }
        await #expect(throws: DatabaseError.readOnly) { _ = try await RedisSlowLog.reset(session: readOnly) }
        await #expect(throws: DatabaseError.readOnly) { try await RedisSlowLog.reset(on: RedisToolsTesting.primary1, session: readOnly) }
        #expect(readOnly.sent.isEmpty)
    }

    // MARK: Settings

    @Test("Settings read from CONFIG GET slowlog*, with Redis 8.12’s argument limits")
    func settings() async throws {
        let modern = RedisToolsTesting.standalone { _, _, _ in RedisToolsFixtures.redis8SlowLogConfig }
        let settings = try #require(try await RedisSlowLog.settings(session: modern).first?.settings)
        #expect(settings == RedisSlowLogSettings(slowerThan: 10_000, maxLength: 128, maxArguments: 32, maxStringLength: 128))
        #expect(modern.sentLines == ["CONFIG GET slowlog*"])

        let old = RedisToolsTesting.standalone { _, _, _ in RedisToolsFixtures.redis62SlowLogConfig }
        let oldSettings = try #require(try await RedisSlowLog.settings(session: old).first?.settings)
        #expect(oldSettings.maxArguments == nil && oldSettings.maxStringLength == nil)
        #expect(oldSettings.slowerThan == 10_000)
    }

    @Test("A server that won’t share its settings says why: catches a managed service’s refusal shown as defaults", arguments: [
        (RedisToolsFixtures.redis8NoPermConfig, "isn’t allowed"),
        (RedisValue.error(RedisError(message: "ERR unknown command 'CONFIG', with args beginning with: 'GET' 'slowlog*' ")), "doesn’t offer CONFIG GET"),
    ])
    func settingsRefused(_ reply: RedisValue, _ wording: String) async {
        let session = RedisToolsTesting.standalone { _, _, _ in reply }
        do {
            _ = try await RedisSlowLog.settings(session: session)
            Issue.record("Expected the refusal to be thrown")
        } catch let error as RedisServerConfigError {
            #expect(error.errorDescription?.contains(wording) == true)
        } catch {
            Issue.record("Unexpected \(error)")
        }
    }

    @Test("Changing the settings sets each one given on every primary and reads them back")
    func apply() async throws {
        let session = RedisToolsTesting.clusterSession { command, _, _ in
            command.name == "CONFIG" && command.arguments[1] == Data("SET".utf8) ? .ok : .strings("slowlog-log-slower-than", "0", "slowlog-max-len", "512")
        }
        let nodes = try await RedisSlowLog.apply(slowerThan: 0, maxLength: 512, session: session)
        #expect(nodes.map(\.node) == RedisToolsTesting.primaries)
        #expect(nodes.allSatisfy { $0.settings == RedisSlowLogSettings(slowerThan: 0, maxLength: 512) && $0.problem == nil })
        let lines = session.sent.filter { $0.node == RedisToolsTesting.primary1 }.map(\.command.description)
        #expect(lines == ["CONFIG SET slowlog-log-slower-than 0", "CONFIG SET slowlog-max-len 512", "CONFIG GET slowlog*"])

        let onlyThreshold = RedisToolsTesting.standalone { command, _, _ in command.arguments[1] == Data("SET".utf8) ? .ok : RedisToolsFixtures.redis8SlowLogConfig }
        _ = try await RedisSlowLog.apply(slowerThan: 25_000, session: onlyThreshold)
        #expect(onlyThreshold.sentLines == ["CONFIG SET slowlog-log-slower-than 25000", "CONFIG GET slowlog*"])
    }

    @Test("A node that refuses a change says why while the others change, and impossible values are refused before sending")
    func applyRefusals() async throws {
        let session = RedisToolsTesting.clusterSession { command, _, node in
            if command.arguments[1] == Data("SET".utf8) { return node == RedisToolsTesting.primary3 ? RedisToolsFixtures.redis8NoPermConfig : .ok }
            return RedisToolsFixtures.redis8SlowLogConfig
        }
        let nodes = try await RedisSlowLog.apply(slowerThan: -1, session: session)
        #expect(nodes.filter { $0.problem != nil }.map(\.node) == [RedisToolsTesting.primary3])
        #expect(nodes.last?.settings != nil, "what the refusing node has is still shown")

        let untouched = RedisToolsTesting.standalone { _, _, _ in .ok }
        await #expect(throws: RedisServerConfigError.self) { _ = try await RedisSlowLog.apply(slowerThan: -2, session: untouched) }
        await #expect(throws: RedisServerConfigError.self) { _ = try await RedisSlowLog.apply(maxLength: -1, session: untouched) }
        #expect(untouched.sent.isEmpty)

        let readOnly = RedisToolsTesting.standalone(profile: RedisToolsTesting.readOnlyProfile) { _, _, _ in .ok }
        await #expect(throws: DatabaseError.readOnly) { _ = try await RedisSlowLog.apply(slowerThan: 0, session: readOnly) }
        #expect(readOnly.sent.isEmpty)

        let everywhere = RedisToolsTesting.standalone { command, _, _ in
            command.arguments[1] == Data("SET".utf8) ? RedisToolsFixtures.redis8NoPermConfig : RedisToolsFixtures.redis8NoPermConfig
        }
        await #expect(throws: RedisServerConfigError.self) { _ = try await RedisSlowLog.apply(slowerThan: 0, session: everywhere) }
    }

    // MARK: Units

    @Test("Thresholds convert between milliseconds and microseconds, and -1 stays “off” in both: catches 10 typed in an empty field meaning 10 µs", arguments: [
        (RedisSlowLogUnit.milliseconds, 10_000 as Int64, 10.0), (.milliseconds, 1_500, 1.5), (.microseconds, 1_500, 1_500), (.milliseconds, -1, -1), (.milliseconds, 0, 0),
    ])
    func units(_ unit: RedisSlowLogUnit, _ microseconds: Int64, _ value: Double) {
        #expect(unit.value(microseconds: microseconds) == value)
        #expect(unit.microseconds(value) == microseconds)
    }

    @Test("Fractions of a millisecond are kept, and anything below 0 turns logging off")
    func unitEdges() {
        #expect(RedisSlowLogUnit.milliseconds.microseconds(0.25) == 250)
        #expect(RedisSlowLogUnit.milliseconds.microseconds(-5) == -1)
        #expect(RedisSlowLogUnit.microseconds.microseconds(.nan) == -1)
        #expect(RedisSlowLogUnit.defaultUnit == .milliseconds)
        #expect(RedisSlowLogUnit.microseconds.symbol == "µs")
    }

    @Test("The threshold’s meaning reads as a sentence")
    func summaries() {
        #expect(RedisSlowLogSettings(slowerThan: 10_000, maxLength: 128).summary(in: .milliseconds) == "Commands slower than 10 ms are logged.")
        #expect(RedisSlowLogSettings(slowerThan: 1_500, maxLength: 128).summary(in: .milliseconds) == "Commands slower than 1.5 ms are logged.")
        #expect(RedisSlowLogSettings(slowerThan: 1_500, maxLength: 128).summary(in: .microseconds) == "Commands slower than 1500 µs are logged.")
        #expect(RedisSlowLogSettings(slowerThan: 0, maxLength: 128).summary(in: .milliseconds) == "Every command is logged.")
        #expect(RedisSlowLogSettings(slowerThan: -1, maxLength: 128).summary(in: .milliseconds) == "The slow log is off.")
        #expect(RedisSlowLogSettings.defaults == RedisSlowLogSettings(slowerThan: 10_000, maxLength: 128))
        #expect(RedisSlowLogSettings(slowerThan: -1, maxLength: 1).isOff && RedisSlowLogSettings(slowerThan: 0, maxLength: 1).logsEverything)
    }
}
