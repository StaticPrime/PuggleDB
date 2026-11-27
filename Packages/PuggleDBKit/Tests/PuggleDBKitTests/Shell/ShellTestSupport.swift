import Foundation
import Testing
@testable import PuggleDBKit

/// Shells connected through the real client to the in-memory server, and what their runs reported.
enum ShellTest {
    /// A server whose `shop` database holds collections given as shell-syntax documents.
    static func server(_ collections: [String: [String]] = [:], database: String = "shop", indexes: [String: [BSONDocument]] = [:]) throws
        -> InMemoryMongoServer {
        try SampleTest.server(database, collections: collections, indexes: indexes)
    }

    static func session(_ server: some MongoCommandHandler, readOnly: Bool = false) async throws -> any MongoSession {
        let connector = MongoClientConnector(
            transportFactory: InMemoryTransportFactory(handler: server), dnsResolver: StaticDNSResolver(), appVersion: "9.9.9"
        )
        var profile = ConnectionProfile(id: ConnectionProfile.ID(UUID()))
        profile.apply(try ConnectionString.parse("mongodb://localhost:27017"))
        profile.isReadOnly = readOnly
        return try await connector.connect(ConnectionRequest(profile: profile, secrets: ConnectionSecrets()))
    }

    /// A shell on `database` of a new session to `server`; `body` runs with it, and both are closed after.
    static func withShell(
        _ server: some MongoCommandHandler,
        database: String = "shop",
        readOnly: Bool = false,
        options: MongoShell.Options = MongoShell.Options(),
        _ body: (MongoShell, any MongoSession) async throws -> Void
    ) async throws {
        let session = try await session(server, readOnly: readOnly)
        let shell = MongoShell(session: session, database: database, options: options)
        do {
            try await body(shell, session)
        } catch {
            await shell.close()
            await session.disconnect()
            throw error
        }
        await shell.close()
        await session.disconnect()
    }

    /// Runs `script` and collects what it reported.
    static func run(_ shell: MongoShell, _ script: String) async -> ShellRun {
        var events: [ShellEvent] = []
        for await event in shell.run(script) { events.append(event) }
        return ShellRun(events: events)
    }

    static func document(_ text: String) throws -> BSONDocument {
        try ShellSyntax.parseDocument(text)
    }
}

/// The events of one run.
struct ShellRun {
    var events: [ShellEvent]

    var results: [ShellResult] {
        events.compactMap { event in
            if case .result(let result, _) = event { result } else { nil }
        }
    }

    var outputs: [String] {
        events.compactMap { event in
            if case .output(let text) = event { text } else { nil }
        }
    }

    var started: [ShellStatement] {
        events.compactMap { event in
            if case .started(let statement) = event { statement } else { nil }
        }
    }

    var failure: ShellError? {
        events.lazy.compactMap { event in
            if case .failed(let error, _) = event { error } else { nil }
        }.first
    }

    var failedStatement: ShellStatement? {
        events.lazy.compactMap { event -> ShellStatement? in
            if case .failed(_, let statement) = event { statement } else { nil }
        }.first
    }

    var databaseChanges: [String] {
        events.compactMap { event in
            if case .databaseChanged(let name) = event { name } else { nil }
        }
    }

    /// `.finished`'s `interrupted`, or nil when the run never finished.
    var interrupted: Bool? {
        guard case .finished(_, let interrupted)? = events.last else { return nil }
        return interrupted
    }

    var isFinished: Bool { interrupted != nil }

    /// The one result, which must be documents.
    func documents() throws -> [BSONDocument] {
        guard failure == nil else { throw ShellRunError(description: "the run failed: \(failure?.message ?? "")") }
        guard case .documents(let documents)? = results.last else { throw ShellRunError(description: "no documents result in \(results)") }
        return documents
    }

    /// The last result, which must be a value.
    func value() throws -> String {
        guard failure == nil else { throw ShellRunError(description: "the run failed: \(failure?.message ?? "")") }
        guard case .value(let text)? = results.last else { throw ShellRunError(description: "no value result in \(results)") }
        return text
    }
}

struct ShellRunError: Error, CustomStringConvertible {
    var description: String
}

/// Answers confirmations as told and remembers what was asked.
final class ConfirmationLog: Sendable {
    private let state: LockedValue<(answer: Bool, asked: [ShellConfirmation])>

    init(answer: Bool) {
        state = LockedValue((answer, []))
    }

    var asked: [ShellConfirmation] { state.value.asked }

    var options: MongoShell.Options {
        MongoShell.Options(confirm: { [self] confirmation in
            self.state.withLock { state in
                state.asked.append(confirmation)
                return state.answer
            }
        })
    }
}
