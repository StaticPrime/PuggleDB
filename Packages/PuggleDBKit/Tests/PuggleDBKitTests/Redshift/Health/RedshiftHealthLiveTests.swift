import Foundation
import Testing
@testable import PuggleDBKit

/// Table Health against the local Redshift stand-in that `rs-run.sh` starts, through PuggleDB's own Redshift connector:
/// who signed in, SVV_TABLE_INFO for a superuser and for a regular user, the other views Table Health reads on a cluster
/// and on a workgroup, every kind of VACUUM and ANALYZE's forms each run alone on a connection of their own, with the
/// reason they must (Redshift refuses VACUUM inside a transaction block), what SYS_VACUUM_HISTORY and SYS_ANALYZE_HISTORY
/// then record, and ANALYZE COMPRESSION's suggestions, applied in place. Each test makes its own table in dev's public
/// schema and drops it.
///
/// From Packages/PuggleDBKit:
/// `../../../rs-run.sh -- ../../../slot.sh swift test -j 4 --skip-build --scratch-path ../../../.build-<worktree> --filter RedshiftHealthLive`
@Suite("Live: Redshift table health", .enabled(if: RedshiftLive.isAvailable), .serialized, .timeLimit(.minutes(5)))
struct RedshiftHealthLiveTests {
    static let database = "dev"
    static let rowCount = 200

    // MARK: Sessions and tables

    /// A session signed in as `user` to the cluster, or to the workgroup, with PuggleDB's connector and TLS checked
    /// against the run's CA. Call it inside `RedshiftLive.withOverrides`.
    static func session(as user: String, serverless: Bool = false) async throws -> any RedshiftSession {
        let parts = try #require(RedshiftLive.parts(of: serverless ? RedshiftLive.serverlessURL : RedshiftLive.url))
        let pem = try #require(RedshiftLive.caPEM, "The run has no CA.")
        let password = try #require(RedshiftLive.password(of: user), "The stand-in has no user \(user).")
        let profile = RedshiftProfile(name: "Table Health live", deployment: RedshiftEndpoint(host: parts.host)?.deployment ?? .provisioned,
                                      host: parts.host, port: parts.port, database: database, user: user, authentication: .password,
                                      sslMode: .verifyFull, tls: TLSSettings(caCertificate: CACertificate(fileName: "standin-ca.pem", pem: pem)))
        return try await RedshiftConnector(appVersion: "tests").open(profile, secrets: ConnectionSecrets(password: password))
    }

    /// Runs `body` with a session as `user`, signed out afterwards.
    static func withSession<Value>(as user: String, serverless: Bool = false, _ body: (any RedshiftSession) async throws -> Value) async throws
        -> Value {
        try await RedshiftLive.withOverrides {
            let session = try await Self.session(as: user, serverless: serverless)
            do {
                let value = try await body(session)
                await session.disconnect()
                return value
            } catch {
                await session.disconnect()
                throw error
            }
        }
    }

    /// Runs `body` with a new table in dev's public schema that `user` made, `rowCount` rows of (id, name, placed),
    /// dropped afterwards. With `rawEncodings`, each column is stored uncompressed. `layout` follows the column list, as
    /// in `DISTSTYLE EVEN COMPOUND SORTKEY (placed)`; without it, Redshift chooses the table's distribution and sort key.
    static func withTable(as user: String, rawEncodings: Bool = false, layout: String? = nil,
                          _ body: (RelationalObjectRef, any RedshiftSession) async throws -> Void) async throws {
        try await withSession(as: user) { session in
            let name = "puggledb_t_health_\(UInt32.random(in: 1...UInt32.max))"
            let table = RelationalObjectRef(database: database, schema: "public", name: name)
            let encode = rawEncodings ? " ENCODE RAW" : ""
            let columns = "(id INTEGER\(encode), name VARCHAR(40)\(encode), placed DATE\(encode))"
            _ = try await session.execute("CREATE TABLE public.\(name) " + columns + (layout.map { " " + $0 } ?? ""), in: database)
            do {
                let values = (1...rowCount).map { row in
                    "(\(row), 'customer \(row % 37)', '2026-\(String(format: "%02d", row % 12 + 1))-\(String(format: "%02d", row % 28 + 1))')"
                }
                _ = try await session.execute("INSERT INTO public.\(name) (id, name, placed) VALUES " + values.joined(separator: ", "), in: database)
                try await body(table, session)
            } catch {
                await drop(name, on: session)
                throw error
            }
            _ = try await session.execute("DROP TABLE IF EXISTS public.\(name)", in: database)
        }
    }

    /// Drops a table the suite made, on a task of its own, so it still goes when the test's task was cancelled at its
    /// time limit, and within 30 seconds, so it doesn't wait for long behind a lock.
    static func drop(_ name: String, on session: any RedshiftSession) async {
        await Task {
            _ = try? await session.execute("DROP TABLE IF EXISTS public.\(name)", parameters: [], in: Self.database,
                                           options: RelationalExecuteOptions(timeout: .seconds(30)))
        }.value
    }

    /// The table's OID, which SVV_TABLE_INFO and the history views name it by.
    static func oid(of table: RelationalObjectRef, on session: any RedshiftSession) async throws -> Int64? {
        let result = try await session.query("SELECT oid FROM pg_class WHERE relname = \(RedshiftLiterals.string(table.name))", in: database)
        return result.rows.first?.first.flatMap { $0.flatMap { Int64($0) } }
    }

    /// Runs `body` on a connection of its own to dev, then rolls back the transaction it left open, if any, and closes
    /// it, whichever way `body` ends.
    static func withConnection(on session: any RedshiftSession, _ body: (any RelationalConnection) async throws -> Void) async throws {
        let connection = try await session.openConnection(to: database)
        do {
            try await body(connection)
        } catch {
            await end(connection)
            throw error
        }
        await end(connection)
    }

    /// Rolls back the connection's open transaction, if it has one, and closes it.
    static func end(_ connection: any RelationalConnection) async {
        if await connection.transactionStatus != .idle { _ = try? await connection.execute("ROLLBACK") }
        await connection.close()
    }

    /// The server's words for an error, when it's the server's.
    static func serverMessage(_ error: (any Error)?) -> RelationalMessage? {
        (error as? any RelationalServerError)?.serverMessage
    }

    /// The stand-in's events so far, in order, each with its fields as text.
    static func eventsAsText() -> [[String: String]] {
        RedshiftLive.events().map { event in
            event.mapValues { value in
                if let text = value as? String { return text }
                if let number = value as? NSNumber { return number.stringValue }
                return "\(value)"
            }
        }
    }

    /// The last statement the stand-in saw whose text, trimmed, `matches`, once it has written its event: the session
    /// that sent it, and what that session sent from its start up to and including it, trimmed. A session is its process
    /// ID, which a later session can be given again, so only what follows the session's start before the statement
    /// counts.
    static func sent(_ matches: (String) -> Bool) async -> (session: String, statements: [String])? {
        func text(_ event: [String: String]) -> String? { event["text"]?.trimmingCharacters(in: .whitespacesAndNewlines) }
        _ = await RedshiftLive.waitForEvent(named: "statement") { event in text(event).map(matches) ?? false }
        let events = eventsAsText()
        guard let index = events.lastIndex(where: { $0["event"] == "statement" && text($0).map(matches) == true }),
              let session = events[index]["session"] else { return nil }
        let start = events[..<index].lastIndex { $0["event"] == "sessionStarted" && $0["session"] == session } ?? events.startIndex
        let statements = events[start...index].filter { $0["event"] == "statement" && $0["session"] == session }.compactMap(text)
        return (session, statements)
    }

    /// The statement `text` as the stand-in saw it, as `sent(_:)` gives it. The text must name the test's own table:
    /// other tests, in this suite and in the suites run beside it, send the same statements for tables of their own,
    /// so a text that doesn't name it could find another test's session.
    static func sent(_ text: String, naming table: RelationalObjectRef) async -> (session: String, statements: [String])? {
        #expect(text.contains(table.name), "\(text) doesn't name \(table.name), so it can't tell this test's session from another's")
        guard text.contains(table.name) else { return nil }
        return await sent { $0 == text }
    }

    /// Checks that `statement`, which names `table`, ran alone, as the runner sends it: on a session other than the one
    /// that made the table, with no transaction begun on it first.
    static func expectAlone(_ statement: String, madeOn table: RelationalObjectRef) async {
        let ran = await sent(statement, naming: table)
        let made = await sent { $0.hasPrefix("CREATE TABLE public.\(table.name) ") }
        #expect(ran != nil && made != nil && ran?.session != made?.session,
                "\(statement) ran on session \(ran?.session ?? "none"), the table was made on \(made?.session ?? "none")")
        let before = ran?.statements.dropLast() ?? []
        let begins = before.contains { text in ["BEGIN", "START TRANSACTION"].contains { text.uppercased().hasPrefix($0) } }
        #expect(!begins, "\(Array(before))")
    }

    // MARK: Who signed in

    @Test("Table Health knows who signed in, as pg_user says: puggle_admin is a superuser and puggle isn't")
    func access() async throws {
        let admin = try await Self.withSession(as: "puggle_admin") { try await RedshiftHealthAccess.read(in: Self.database, on: $0) }
        let user = try await Self.withSession(as: "puggle") { try await RedshiftHealthAccess.read(in: Self.database, on: $0) }
        #expect(admin == RedshiftHealthAccess(user: "puggle_admin", isSuperuser: true))
        #expect(user == RedshiftHealthAccess(user: "puggle", isSuperuser: false))
    }

    // MARK: SVV_TABLE_INFO

    @Test("SVV_TABLE_INFO lists a table with rows for a superuser, by its OID, with its rows: those deleted count until a VACUUM, the visible ones don't")
    func tableInfoForSuperuser() async throws {
        try await Self.withTable(as: "puggle") { table, user in
            _ = try await user.execute("DELETE FROM public.\(table.name) WHERE id <= 50", in: Self.database)
            let oid = try await Self.oid(of: table, on: user)
            let found = try await Self.withSession(as: "puggle_admin") { admin in
                try await RedshiftHealthTables.list(schema: "public", table: table.name, in: Self.database, on: admin)
            }
            #expect(found.map(\.name) == [table.name])
            let info = try #require(found.first)
            #expect(info.database == Self.database && info.schema == "public")
            #expect(oid != nil && info.tableID == oid)
            #expect(info.rows == Int64(Self.rowCount))
            #expect(info.visibleRows == Int64(Self.rowCount - 50))
            #expect(info.sizeMB != nil && info.statsOff != nil)
        }
    }

    @Test("SVV_TABLE_INFO for a regular user: refused in Redshift's words or without the tables they can't see, a superuser's among them")
    func tableInfoForRegularUser() async throws {
        try await Self.withTable(as: "puggle_admin") { table, admin in
            let seen: [RedshiftHealthTable]? = try await Self.withSession(as: "puggle") { user in
                do {
                    return try await RedshiftHealthTables.list(in: Self.database, on: user)
                } catch {
                    let message = Self.serverMessage(error)
                    #expect(message?.code == "42501", "\(error.localizedDescription)")
                    return nil
                }
            }
            if let seen { #expect(!seen.contains { $0.name == table.name }) }
            let all = try await RedshiftHealthTables.list(schema: "public", table: table.name, in: Self.database, on: admin)
            #expect(all.map(\.name) == [table.name])
        }
    }

    // MARK: The other views

    @Test("Every view Table Health reads answers a superuser on the cluster, and the cluster's storage lists its nodes")
    func clusterViews() async throws {
        try await Self.withSession(as: "puggle_admin") { admin in
            _ = try await RedshiftHealthRecommendations.list(in: Self.database, on: admin)
            _ = try await RedshiftHealthVacuum.history(in: Self.database, on: admin)
            _ = try await RedshiftHealthVacuum.progress(in: Self.database, on: admin)
            _ = RedshiftHealthVacuum.summaries(from: try await admin.query(RedshiftHealthVacuum.summarySQL(), in: Self.database))
            _ = RedshiftHealthVacuum.events(from: try await admin.query(RedshiftHealthVacuum.eventsSQL(tableID: 1), in: Self.database))
            _ = try await RedshiftHealthAnalyze.history(in: Self.database, on: admin)
            let storage = try await RedshiftHealthStorage.cluster(in: Self.database, on: admin)
            #expect(!storage.nodes.isEmpty)
        }
    }

    @Test("On the workgroup, SYS_SERVERLESS_USAGE answers, and the views only a cluster has are refused as missing")
    func workgroupViews() async throws {
        try await Self.withSession(as: "puggle_admin", serverless: true) { admin in
            _ = try await RedshiftHealthStorage.serverless(in: Self.database, on: admin)
            _ = try await RedshiftHealthVacuum.history(in: Self.database, on: admin)
            let clusterOnly = [RedshiftHealthVacuum.progressSQL, RedshiftHealthVacuum.summarySQL(), RedshiftHealthVacuum.eventsSQL(tableID: 1),
                               RedshiftHealthStorage.nodesSQL]
            for sql in clusterOnly {
                let error = await #expect(throws: (any Error).self, "\(sql)") { _ = try await admin.query(sql, in: Self.database) }
                #expect(Self.serverMessage(error)?.code == "42P01", "\(sql): \(error?.localizedDescription ?? "")")
            }
        }
    }

    // MARK: VACUUM

    @Test("VACUUM FULL runs alone on a connection of its own, and the same VACUUM inside a transaction block is refused with 25001")
    func vacuumFull() async throws {
        try await Self.withTable(as: "puggle") { table, user in
            let options = RedshiftHealthVacuumOptions(kind: .full, table: table)
            #expect(RedshiftHealthVacuum.problems(options).isEmpty)
            let change = RedshiftHealthVacuum.change(options)
            let runs = try await RedshiftHealthRunner.run(change, in: Self.database, on: user)
            #expect(runs.map(\.statement) == change.statements)
            await Self.expectAlone(change.statements[0], madeOn: table)

            // Why it runs alone: Redshift refuses it inside a transaction block.
            try await Self.withConnection(on: user) { connection in
                _ = try await connection.execute("BEGIN")
                let refusal = await #expect(throws: (any Error).self) { _ = try await connection.execute(change.statements[0]) }
                let message = Self.serverMessage(refusal)
                #expect(message?.code == "25001" && message?.message.contains("cannot run inside a transaction block") == true,
                        "\(refusal?.localizedDescription ?? "")")
            }
        }
    }

    @Test("Each kind of VACUUM runs alone with its threshold and BOOST, and SYS_VACUUM_HISTORY then has the person's vacuum of the table")
    func vacuumKinds() async throws {
        // EVEN distribution and a compound sort key: RECLUSTER refuses ALL distribution, which Redshift gives a small table
        // whose distribution it chooses.
        try await Self.withTable(as: "puggle", layout: "DISTSTYLE EVEN COMPOUND SORTKEY (placed)") { table, user in
            let oid = try #require(try await Self.oid(of: table, on: user))
            let kinds: [RedshiftHealthVacuumOptions] = [
                RedshiftHealthVacuumOptions(kind: .full, table: table, thresholdPercent: 99, boost: true),
                RedshiftHealthVacuumOptions(kind: .sortOnly, table: table, thresholdPercent: 99, boost: true),
                RedshiftHealthVacuumOptions(kind: .deleteOnly, table: table, thresholdPercent: 90),
                RedshiftHealthVacuumOptions(kind: .recluster, table: table),
            ]
            for options in kinds {
                #expect(RedshiftHealthVacuum.problems(options).isEmpty)
                let startedAt = Date()
                let change = RedshiftHealthVacuum.change(options)
                let runs = try await RedshiftHealthRunner.run(change, in: Self.database, on: user)
                #expect(runs.map(\.statement) == change.statements)
                await Self.expectAlone(change.statements[0], madeOn: table)
                let records = try await RedshiftHealthVacuum.history(tableID: oid, limit: 20, in: Self.database, on: user)
                let mine = records.first { !$0.isAutomatic && $0.kind == options.kind && !$0.isRunning }
                #expect(mine != nil, "\(change.statements[0]): \(records.map { "\($0.type) \($0.status)" })")
                #expect(!RedshiftHealthVacuum.outcome(of: options, records: records, startedAt: startedAt).contains("no record of it"))
            }
        }
    }

    @Test("VACUUM REINDEX of a table with an interleaved sort key runs alone, and SYS_VACUUM_HISTORY then has the person's reindex of it")
    func vacuumReindex() async throws {
        try await Self.withTable(as: "puggle", layout: "INTERLEAVED SORTKEY (id, placed)") { table, user in
            let oid = try #require(try await Self.oid(of: table, on: user))
            let options = RedshiftHealthVacuumOptions(kind: .reindex, table: table)
            #expect(RedshiftHealthVacuum.problems(options).isEmpty)
            let startedAt = Date()
            let change = RedshiftHealthVacuum.change(options)
            #expect(change.statements == ["VACUUM REINDEX public.\(table.name)"])
            let runs = try await RedshiftHealthRunner.run(change, in: Self.database, on: user)
            #expect(runs.map(\.statement) == change.statements)
            await Self.expectAlone(change.statements[0], madeOn: table)
            let records = try await RedshiftHealthVacuum.history(tableID: oid, limit: 20, in: Self.database, on: user)
            #expect(records.contains { !$0.isAutomatic && $0.kind == .reindex && !$0.isRunning }, "\(records.map { "\($0.type) \($0.status)" })")
            #expect(!RedshiftHealthVacuum.outcome(of: options, records: records, startedAt: startedAt).contains("no record of it"))
        }
    }

    // MARK: ANALYZE

    @Test("ANALYZE of chosen columns runs alone on a connection of its own and says it analyzed the table")
    func analyzeChosenColumns() async throws {
        try await Self.withTable(as: "puggle") { table, user in
            let options = RedshiftHealthAnalyzeOptions(table: table, columns: .chosen(["id", "placed"]))
            #expect(RedshiftHealthAnalyze.problems(options).isEmpty)
            let change = RedshiftHealthAnalyze.change(options)
            let runs = try await RedshiftHealthRunner.run(change, in: Self.database, on: user)
            #expect(runs.map(\.statement) == change.statements && change.statements.count == 1)
            #expect(RedshiftHealthAnalyze.outcome(runs, options: options) == "Analyzed public.\(table.name).")
            await Self.expectAlone(change.statements[0], madeOn: table)
        }
    }

    @Test("ANALYZE of predicate columns analyzes every column of a table without any; ALL COLUMNS just after is skipped; with the threshold at 0 it runs after SET on the same connection")
    func analyzeForms() async throws {
        try await Self.withTable(as: "puggle") { table, user in
            let predicate = RedshiftHealthAnalyzeOptions(table: table, columns: .predicate)
            let first = try await RedshiftHealthRunner.run(RedshiftHealthAnalyze.change(predicate), in: Self.database, on: user)
            #expect(RedshiftHealthAnalyze.outcome(first, options: predicate)
                        == "Analyzed every column of public.\(table.name): Redshift had no predicate columns for it yet.", "\(first.flatMap(\.lines))")

            let all = RedshiftHealthAnalyzeOptions(table: table, columns: .all)
            let again = try await RedshiftHealthRunner.run(RedshiftHealthAnalyze.change(all), in: Self.database, on: user)
            #expect(RedshiftHealthAnalyze.outcome(again, options: all).hasPrefix("Redshift skipped public.\(table.name)"), "\(again.flatMap(\.lines))")

            let forced = RedshiftHealthAnalyzeOptions(table: table, columns: .all, thresholdPercent: 0)
            let change = RedshiftHealthAnalyze.change(forced)
            #expect(change.statements.first == "SET analyze_threshold_percent TO 0" && change.statements.count == 2)
            let runs = try await RedshiftHealthRunner.run(change, in: Self.database, on: user)
            #expect(runs.count == 2)
            #expect(RedshiftHealthAnalyze.outcome(runs, options: forced) == "Analyzed public.\(table.name).", "\(runs.flatMap(\.lines))")
            // SET and the ANALYZE it's for share a session of their own. The ANALYZE names the test's table, so it finds that
            // session; other tests send the same SET.
            await Self.expectAlone(change.statements[1], madeOn: table)
            let ran = await Self.sent(change.statements[1], naming: table)
            #expect(ran?.statements.suffix(2) == ArraySlice(change.statements), "\(ran?.statements ?? [])")

            let oid = try await Self.oid(of: table, on: user)
            let history = try await Self.withSession(as: "puggle_admin") { admin in
                try await RedshiftHealthAnalyze.history(tableID: oid, limit: 20, in: Self.database, on: admin)
            }
            #expect(history.contains { !$0.isAutomatic && $0.statusTitle == "Skipped" } && history.contains { !$0.isAutomatic && $0.statusTitle != "Skipped" },
                    "\(history.map(\.status))")
        }
    }

    // MARK: ANALYZE COMPRESSION

    @Test("ANALYZE COMPRESSION runs alone and suggests an encoding for each column, and applying them changes each column's encoding in place")
    func analyzeCompression() async throws {
        try await Self.withTable(as: "puggle", rawEncodings: true) { table, user in
            let options = RedshiftHealthCompressionOptions(table: table, sampleRows: 1_000)
            #expect(RedshiftHealthCompression.problems(options).isEmpty)
            let change = RedshiftHealthCompression.change(options)
            #expect(change.statements.count == 1 && change.statements[0].hasSuffix(" COMPROWS 1000"))
            let runs = try await RedshiftHealthRunner.run(change, in: Self.database, on: user)
            await Self.expectAlone(change.statements[0], madeOn: table)
            let suggestions = RedshiftHealthCompression.suggestions(from: runs.flatMap(\.results))
            #expect(Set(suggestions.map(\.column)) == ["id", "name", "placed"], "\(suggestions)")
            #expect(suggestions.allSatisfy { $0.table == table.name && $0.isEncoding }, "\(suggestions)")

            let columns = try await RedshiftHealthCompression.columns(of: table, on: user)
            #expect(columns.map(\.name) == ["id", "name", "placed"])
            let apply = try RedshiftHealthCompression.change(applying: suggestions, to: table, columns: columns, writer: RedshiftDialect())
            _ = try await RedshiftHealthRunner.run(apply, in: Self.database, on: user)
            let after = try await RedshiftHealthCompression.columns(of: table, on: user)
            for suggestion in suggestions where columns.first(where: { $0.name == suggestion.column })?.encodingName != suggestion.encoding.uppercased() {
                #expect(after.first { $0.name == suggestion.column }?.encodingName == suggestion.encoding.uppercased(), "\(suggestion.column)")
            }
        }
    }
}
