import Foundation
@testable import PuggleDBKit

// Shared by the Redshift transfer suites; add to it rather than writing another.

/// Sessions, tables and types for the Redshift transfer tests.
enum RedshiftTransferTest {
    static let dialect = RedshiftDialect(serverVersion: "1.0.77467")
    static let events = RelationalObjectRef(database: "dev", schema: "public", name: "events")

    /// A scripted session of Redshift's: BEGIN, COMMIT and ROLLBACK answered as Redshift does, everything else by
    /// `respond` (nil: a count of 1). `dialect` may be another's, for a catalog the test fills in.
    static func session(dialect: any RelationalDialect = dialect,
                        respond: @escaping @Sendable (String, String) throws -> [RelationalEvent]? = { _, _ in nil }) -> ScriptedRelationalSession {
        ScriptedRelationalSession(kind: .redshift, dialect: dialect, serverDescription: "Amazon Redshift 1.0.77467", serverVersion: "1.0.77467", user: "awsuser",
                                  defaultDatabase: "dev", databases: [RelationalDatabase(name: "dev"), RelationalDatabase(name: "sales")]) { sql, _, database in
            if let events = try respond(sql, database) { return events }
            switch sql {
            case "BEGIN": return [.transactionStatus(.inTransaction)]
            case "COMMIT", "ROLLBACK": return [.transactionStatus(.idle)]
            default: return [Scripted.affected(1)]
            }
        }
    }

    /// What a session ran on its own connections, without BEGIN, COMMIT and ROLLBACK.
    static func statements(_ session: ScriptedRelationalSession) -> [String] {
        session.calls.filter(\.isDedicated).map(\.sql).filter { !["BEGIN", "COMMIT", "ROLLBACK"].contains($0) }
    }

    /// A refusal inside a transaction, which ends it, as every error in one does in Redshift.
    static func refusal(_ text: String) -> [RelationalEvent] {
        [.message(Scripted.error(text)), .transactionStatus(.failed)]
    }

    /// A table's name as the dialect writes it in statements.
    static func name(_ ref: RelationalObjectRef) -> String { dialect.qualifiedName(ref) }

    /// Column names as the dialect writes them, separated by commas.
    static func columns(_ names: String...) -> String { names.map { dialect.quoteIdentifier($0) }.joined(separator: ", ") }

    static func type(_ name: String, _ category: RelationalValueCategory = .other) -> RelationalColumnType {
        RelationalColumnType(name: name, category: category)
    }

    static let bigint = type("bigint", .integer)
    static let varchar = type("character varying(256)", .text)
    static let superType = type("super")
}

/// A Redshift session with no server behind it: a `ScriptedRelationalSession`'s answers, as a `RedshiftSession`.
final class RedshiftScriptedSession: RedshiftSession, @unchecked Sendable {
    // Unchecked: both are constants, and the scripted session guards its own state.
    let scripted: ScriptedRelationalSession
    let profile: RedshiftProfile

    init(_ scripted: ScriptedRelationalSession, profile: RedshiftProfile = RedshiftProfile()) {
        self.scripted = scripted
        self.profile = profile
    }

    var kind: DatabaseKind { .redshift }
    var dialect: any RelationalDialect { scripted.dialect }
    var serverDescription: String { scripted.serverDescription }
    var serverVersion: String { scripted.serverVersion }
    var user: String { scripted.user }
    var isReadOnly: Bool { scripted.isReadOnly }
    var defaultDatabase: String { scripted.defaultDatabase }

    func databases() async throws -> [RelationalDatabase] { try await scripted.databases() }

    func withConnection<T: Sendable>(to database: String, _ body: @Sendable (any RelationalConnection) async throws -> T) async throws -> T {
        try await scripted.withConnection(to: database, body)
    }

    func openConnection(to database: String) async throws -> any RelationalConnection { try await scripted.openConnection(to: database) }

    func openRedshiftConnection(to database: String) async throws -> any RedshiftConnection {
        throw DatabaseError.connection(message: "A scripted session has no Redshift connections.")
    }

    func disconnect() async { await scripted.disconnect() }
}

/// A connection whose every run waits until it's cancelled, then ends with Redshift's words for a cancelled query, as a
/// long INSERT … SELECT does when it's stopped.
final class RedshiftWaitingConnection: RelationalConnection, @unchecked Sendable {
    // Unchecked: `cancels` and `sent` are LockedValues.
    let database: String
    private let cancels = LockedValue(0)
    private let sent = LockedValue<[String]>([])

    init(database: String = "dev") {
        self.database = database
    }

    /// How many times `cancel()` was called.
    var cancelCount: Int { cancels.value }
    /// The SQL of every run, in order.
    var sentSQL: [String] { sent.value }

    var transactionStatus: RelationalTransactionStatus {
        get async { .idle }
    }

    func run(_ sql: String, parameters: [RelationalParameter], options: RelationalExecuteOptions) -> AsyncThrowingStream<RelationalEvent, any Error> {
        sent.withLock { $0.append(sql) }
        let cancels = cancels
        return AsyncThrowingStream { continuation in
            let task = Task {
                while cancels.value == 0, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
                continuation.yield(.message(Scripted.error("Query (8132) cancelled on user's request")))
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func cancel() async {
        cancels.withLock { $0 += 1 }
    }

    func setMessageHandler(_ handler: (@Sendable (RelationalMessage) -> Void)?) async {}

    func close() async {}
}
