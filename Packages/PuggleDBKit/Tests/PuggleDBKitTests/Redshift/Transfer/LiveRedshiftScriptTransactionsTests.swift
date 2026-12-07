import Foundation
import Testing
@testable import PuggleDBKit

/// Run SQL File… and script tasks in one transaction, against the local Redshift stand-in that `rs-run.sh` starts: why
/// a script holding TRUNCATE, VACUUM or a BEGIN and COMMIT of its own is refused, shown on the stand-in as Redshift
/// behaves (a TRUNCATE commits the transaction it runs in, with what ran before it; VACUUM is refused inside a
/// transaction block with 25001; the script's COMMIT closes the transaction it runs in halfway), and the refusal, which
/// comes before anything is sent, so the script's tables stay as they were. Each test works on tables of its own in
/// dev's public schema (`puggledb_t_…`), and drops them afterwards.
@Suite("Live: Redshift scripts in one transaction", .enabled(if: RedshiftLive.isAvailable), .timeLimit(.minutes(2)))
struct LiveRedshiftScriptTransactionsTests {
    static let oneTransaction = RelationalScriptRunner.Options(singleTransaction: true)

    /// A session signed in as puggle to the run's cluster over TLS from the run's CA, signed out after `body`.
    static func withSession<T>(_ body: (any RedshiftSession) async throws -> T) async throws -> T {
        try await RedshiftLive.withOverrides {
            let parts = try #require(RedshiftLive.parts(), "The run has no cluster.")
            let authority = CACertificate(fileName: "Redshift Stand-In CA.pem", pem: try #require(RedshiftLive.caPEM))
            let profile = RedshiftProfile(name: "Live scripts", deployment: .provisioned, host: parts.host, port: parts.port, database: parts.database,
                                          user: parts.user, tls: TLSSettings(caCertificate: authority))
            let session = try await RedshiftConnector(appVersion: "test").open(profile, secrets: ConnectionSecrets(password: parts.password))
            do {
                let result = try await body(session)
                await session.disconnect()
                return result
            } catch {
                await session.disconnect()
                throw error
            }
        }
    }

    /// Tables of the test's own in dev's public schema, each with the rows 1 and 2, dropped after `body` whether or not
    /// it throws.
    static func withTables<T>(_ names: [String], in session: any RedshiftSession, _ body: ([String]) async throws -> T) async throws -> T {
        let tables = names.map { "public.puggledb_t_\($0)_\(UInt32.random(in: 1...UInt32.max))" }
        do {
            for table in tables {
                _ = try await session.execute("CREATE TABLE \(table) (id integer, note varchar(32))", in: "dev")
            }
            try await refill(tables, in: session)
            let result = try await body(tables)
            await drop(tables, in: session)
            return result
        } catch {
            await drop(tables, in: session)
            throw error
        }
    }

    /// Gives each table just the rows 1 and 2 again.
    static func refill(_ tables: [String], in session: any RedshiftSession) async throws {
        for table in tables {
            _ = try await session.execute("DELETE FROM \(table)", in: "dev")
            _ = try await session.execute("INSERT INTO \(table) (id, note) VALUES (1, 'one'), (2, 'two')", in: "dev")
        }
    }

    static func drop(_ tables: [String], in session: any RedshiftSession) async {
        for table in tables { _ = try? await session.execute("DROP TABLE IF EXISTS \(table)", in: "dev") }
    }

    /// The table's ids, in order.
    static func ids(_ table: String, in session: any RedshiftSession) async throws -> [String] {
        try await session.query("SELECT id FROM \(table) ORDER BY id", in: "dev").rows.map { $0.first.flatMap { $0 } ?? "NULL" }
    }

    /// Runs `statements` inside BEGIN … ROLLBACK on a pooled connection lent to them alone, and gives what the server
    /// said of each: its notices and warnings, and its error when it failed. The pool keeps the connection only when no
    /// transaction is left open on it, and closes it otherwise, which discards whatever the ROLLBACK leaves.
    static func inTransactionBlock(_ statements: [String], in session: any RedshiftSession) async throws -> [[RelationalMessage]] {
        try await session.withConnection(to: "dev") { connection in
            _ = try await connection.execute("BEGIN")
            var said: [[RelationalMessage]] = []
            for statement in statements {
                var messages: [RelationalMessage] = []
                do {
                    for try await event in connection.run(statement) {
                        if case .message(let message) = event { messages.append(message) }
                    }
                } catch let error as any RelationalServerError {
                    messages.append(error.serverMessage)
                }
                said.append(messages)
            }
            _ = try? await connection.execute("ROLLBACK")
            return said
        }
    }

    /// The error among what the server said of a statement; nil when it ran.
    static func error(in messages: [RelationalMessage]) -> RelationalMessage? {
        messages.first { $0.severity == .error }
    }

    @Test("TRUNCATE in a transaction commits what ran before it, so a later failure can't take that back; in one transaction a script holding one is refused before anything is sent, its tables as they were, and without one it runs, each statement kept")
    func truncate() async throws {
        try await Self.withSession { session in
            try await Self.withTables(["kept", "emptied"], in: session) { tables in
                let (kept, emptied) = (tables[0], tables[1])
                let statements = ["DELETE FROM \(kept) WHERE id = 1", "TRUNCATE \(emptied)", "INSERT INTO \(kept) (id, note) VALUES ('three', 'three')"]
                let script = statements.map { $0 + ";\n" }.joined()

                // Why: inside BEGIN, the TRUNCATE commits the DELETE before it, so the ROLLBACK after the failure keeps both.
                let said = try await Self.inTransactionBlock(statements, in: session)
                #expect(said.count == 3 && Self.error(in: said[0]) == nil && Self.error(in: said[1]) == nil && Self.error(in: said[2]) != nil, "\(said)")
                #expect(try await Self.ids(kept, in: session) == ["2"], "TRUNCATE didn't commit the DELETE before it")
                #expect(try await Self.ids(emptied, in: session) == [])

                // The script in one transaction: refused before it sends anything.
                try await Self.refill(tables, in: session)
                await #expect(throws: TransferError("Amazon Redshift can’t run this file in one transaction: TRUNCATE commits the transaction it runs in, "
                                                   + "with everything before it (line 2). Run it statement by statement instead, without one transaction, or "
                                                   + "take that statement out and run it on its own.")) {
                    _ = try await RelationalScriptRunner(script: .text(script), database: "dev", options: Self.oneTransaction).run(session: session)
                }
                #expect(try await Self.ids(kept, in: session) == ["1", "2"])
                #expect(try await Self.ids(emptied, in: session) == ["1", "2"])

                // Without one transaction, each statement is kept as it runs, up to the failure.
                let report = try await RelationalScriptRunner(script: .text(script), database: "dev").run(session: session)
                #expect(report.documents == 2 && report.failed == 1 && report.issues.first?.location == "line 3", "\(report.issues)")
                #expect(try await Self.ids(kept, in: session) == ["2"])
                #expect(try await Self.ids(emptied, in: session) == [])
            }
        }
    }

    @Test("VACUUM is refused inside a transaction block with 25001, so in one transaction a script holding one is refused before anything is sent, and the INSERT before it isn't made")
    func vacuum() async throws {
        try await Self.withSession { session in
            try await Self.withTables(["vacuumed"], in: session) { tables in
                let table = tables[0]

                // Why: Redshift runs VACUUM only outside a transaction block.
                let refusal = Self.error(in: try await Self.inTransactionBlock(["VACUUM \(table)"], in: session).first ?? [])
                #expect(refusal?.code == "25001" && refusal?.message.contains("cannot run inside a transaction block") == true, "\(String(describing: refusal))")

                let script = "INSERT INTO \(table) (id, note) VALUES (3, 'three');\nVACUUM \(table);\n"
                await #expect(throws: TransferError("Amazon Redshift can’t run this file in one transaction: VACUUM can’t run inside a transaction block "
                                                   + "(line 2). Run it statement by statement instead, without one transaction, or take that statement out "
                                                   + "and run it on its own.")) {
                    _ = try await RelationalScriptRunner(script: .text(script), database: "dev", options: Self.oneTransaction).run(session: session)
                }
                #expect(try await Self.ids(table, in: session) == ["1", "2"])
            }
        }
    }

    @Test("A file's own BEGIN inside the transaction it runs in fails nothing and starts no other, and its COMMIT closes that one halfway: what ran before is kept, what follows runs on its own, and a ROLLBACK after can't take the file back; in one transaction such a file is refused before anything is sent, and without one it runs as written")
    func ownTransaction() async throws {
        try await Self.withSession { session in
            try await Self.withTables(["own"], in: session) { tables in
                let table = tables[0]
                let statements = ["BEGIN", "INSERT INTO \(table) (id, note) VALUES (3, 'three')", "COMMIT", "INSERT INTO \(table) (id, note) VALUES (4, 'four')"]
                let script = statements.map { $0 + ";\n" }.joined()

                // Why: inside BEGIN, the file's COMMIT closes the transaction, so the ROLLBACK at the end keeps the rows on both sides of it.
                let said = try await Self.inTransactionBlock(statements, in: session)
                #expect(said.count == 4 && said.allSatisfy { Self.error(in: $0) == nil }, "\(said)")
                #expect(try await Self.ids(table, in: session) == ["1", "2", "3", "4"])

                try await Self.refill(tables, in: session)
                await #expect(throws: TransferError("Amazon Redshift can’t run this file in one transaction: BEGIN starts a transaction, and the file already "
                                                   + "runs in one (line 1); COMMIT closes the transaction the file runs in, keeping everything before it (line 3). "
                                                   + "Run it statement by statement instead, without one transaction, or take those statements out.")) {
                    _ = try await RelationalScriptRunner(script: .text(script), database: "dev", options: Self.oneTransaction).run(session: session)
                }
                #expect(try await Self.ids(table, in: session) == ["1", "2"])

                // Without one transaction, the file's own BEGIN and COMMIT work as written.
                let report = try await RelationalScriptRunner(script: .text(script), database: "dev").run(session: session)
                #expect(report.documents == 4 && report.failed == 0, "\(report.issues)")
                #expect(try await Self.ids(table, in: session) == ["1", "2", "3", "4"])
            }
        }
    }
}
