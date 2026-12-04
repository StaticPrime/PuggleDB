import Foundation
import Testing
@testable import PuggleDBKit

/// Roles, grants, Server Activity, the statistics, the query profiler and maintenance against a live server
/// (`PUGGLEDB_LIVE_PG_URI`, signed in as a superuser the server asks for a password). The query profiler's test does
/// all it can on a server that doesn't load `pg_stat_statements` (`-c shared_preload_libraries=pg_stat_statements`).
/// Every role and database a test makes has a name of its own, and is dropped afterwards.
@Suite("Live: PostgreSQL administration", .enabled(if: PGLive.isAvailable), .inPGTurns, .serialized, .timeLimit(.minutes(3)))
struct PGManagementLiveTests {
    private static func unique(_ prefix: String) -> String {
        prefix + "_" + UUID().uuidString.prefix(8).lowercased()
    }

    private static func run(_ statements: [String], in database: String, on session: any PostgresSession) async throws {
        for statement in statements { _ = try await session.execute(statement, in: database) }
    }

    /// Waits for `condition` to hold, checking every 100 ms, up to `limit`.
    private static func eventually(within limit: Duration = .seconds(20), _ condition: () async throws -> Bool) async throws -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + limit
        while clock.now < deadline {
            if try await condition() { return true }
            try await Task.sleep(for: .milliseconds(100))
        }
        return try await condition()
    }

    /// Grants as sets compare them: who, what, and whether they may grant it.
    private static func held(_ grants: [PGGrant]) -> Set<String> {
        Set(grants.map { "\($0.grantee)/\($0.privilege)/\($0.isGrantable)" })
    }

    // MARK: Roles

    @Test("A role made, changed and dropped with the generated statements reads back as written, and only its password signs in")
    func roleRoundTrip() async throws {
        let session = try await PGLive.session()
        let database = session.profile.initialDatabase
        let name = Self.unique("puggledb_role")
        let renamed = name + "_renamed"
        let group = Self.unique("puggledb_group")
        do {
            try await Self.run(PGRoles.createSQL(PGRole(name: group, comment: "Everyone in sales"), password: nil), in: database, on: session)
            let role = PGRole(name: name, canLogin: true, canCreateDatabases: true, inherits: false, connectionLimit: 5,
                              validUntil: Date(timeIntervalSince1970: 1_900_000_000.25), memberOf: [group], comment: "Ann's sign-in")
            try await Self.run(PGRoles.createSQL(role, password: "Pässwörd ½"), in: database, on: session)
            let created = try #require(try await PGRoles.roles(session: session).first { $0.name == name })
            var expected = role
            expected.oid = created.oid
            #expect(created.oid != 0)
            #expect(created == expected)
            #expect(try await PGRoles.roles(session: session).first { $0.name == group }?.canLogin == false)

            // The server was sent the SCRAM secret, and signs the role in with the password it came from.
            let stored = try await session.query("SELECT rolpassword FROM pg_catalog.pg_authid WHERE rolname = $1", parameters: [name], in: database)
            #expect(stored.rows.first?.first??.hasPrefix("SCRAM-SHA-256$4096:") == true)
            let signedIn = try await PGLive.session(user: name, password: "Pässwörd ½")
            #expect(try await signedIn.query("SELECT current_user AS who", in: database).rows.first?.first == name)
            await signedIn.disconnect()
            await #expect(throws: (any Error).self) { _ = try await PGLive.session(user: name, password: "Passwords") }

            var changed = created
            changed.name = renamed
            changed.canCreateDatabases = false
            changed.canCreateRoles = true
            changed.connectionLimit = -1
            changed.validUntil = nil
            changed.memberOf = []
            changed.comment = nil
            try await Self.run(PGRoles.alterSQL(from: created, to: changed, password: "second secret"), in: database, on: session)
            let roles = try await PGRoles.roles(session: session)
            #expect(roles.first { $0.name == renamed } == changed)
            #expect(!roles.contains { $0.name == name })
            let renamedSession = try await PGLive.session(user: renamed, password: "second secret")
            #expect(try await renamedSession.query("SELECT current_user AS who", in: database).rows.first?.first == renamed)
            await renamedSession.disconnect()
            #expect(PGRoles.alterSQL(from: changed, to: changed, password: nil).isEmpty)

            try await Self.run([PGRoles.dropSQL(renamed), PGRoles.dropSQL(group)], in: database, on: session)
            #expect(!(try await PGRoles.roles(session: session)).contains { $0.name == renamed || $0.name == group })
        } catch {
            for role in [name, renamed, group] {
                _ = try? await session.execute("DROP ROLE IF EXISTS \(PostgresSQL.quoteIdentifier(role))", in: database)
            }
            await session.disconnect()
            throw error
        }
        await session.disconnect()
    }

    // MARK: Grants

    @Test("Grants on a table, a sequence, a schema, a database, a function and a type read back as the GRANTs and REVOKEs leave them")
    func grants() async throws {
        let admin = try await PGLive.session()
        let grantee = Self.unique("puggledb_grantee")
        try await Self.run(PGRoles.createSQL(PGRole(name: grantee), password: nil), in: admin.profile.initialDatabase, on: admin)
        do {
            try await PGLive.withScratchDatabase { session, database in
                try await Self.checkGrants(to: grantee, session: session, database: database)
            }
        } catch {
            _ = try? await admin.execute(PGRoles.dropSQL(grantee), in: admin.profile.initialDatabase)
            await admin.disconnect()
            throw error
        }
        _ = try await admin.execute(PGRoles.dropSQL(grantee), in: admin.profile.initialDatabase)
        await admin.disconnect()
    }

    private static func checkGrants(to grantee: String, session: any PostgresSession, database: String) async throws {
        try await run([
            "CREATE TABLE orders (id integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY, total numeric)",
            "CREATE SEQUENCE invoice_numbers",
            "CREATE SCHEMA \"Sales\"",
            "CREATE FUNCTION \"Sales\".\"total%\"(customer_id integer, since date) RETURNS integer LANGUAGE sql AS 'SELECT 1'",
            "CREATE TYPE \"Sales\".mood AS ENUM ('ok', 'great')",
        ], in: database, on: session)
        let owner = session.user
        let version = session.serverVersion

        // A table nobody granted anything on has its owner's privileges, every one there is.
        let table = PGObjectRef.relation(PGRelationRef(database: database, schema: "public", name: "orders"))
        let tableDefaults = try await PGRoles.grants(on: table, session: session)
        #expect(tableDefaults.map(\.privilege) == PGRoles.privileges(for: table, kind: .table, version: version))
        #expect(tableDefaults.allSatisfy { $0.grantee == owner && $0.grantor == owner && !$0.isGrantable })
        let granted = tableDefaults + [
            PGGrant(grantee: "PUBLIC", privilege: "SELECT"),
            PGGrant(grantee: grantee, privilege: "SELECT", isGrantable: true),
            PGGrant(grantee: grantee, privilege: "UPDATE"),
        ]
        try await run(PGRoles.grantSQL(on: table, from: tableDefaults, to: granted), in: database, on: session)
        let tableGrants = try await PGRoles.grants(on: table, session: session)
        #expect(held(tableGrants) == held(granted))
        #expect(tableGrants.first?.grantee == "PUBLIC")
        // UPDATE and the grant option of SELECT taken back, INSERT given, PUBLIC's SELECT taken away.
        let fewer = tableDefaults + [PGGrant(grantee: grantee, privilege: "SELECT"), PGGrant(grantee: grantee, privilege: "INSERT")]
        try await run(PGRoles.grantSQL(on: table, from: tableGrants, to: fewer), in: database, on: session)
        #expect(held(try await PGRoles.grants(on: table, session: session)) == held(fewer))

        let sequence = PGObjectRef.relation(PGRelationRef(database: database, schema: "public", name: "invoice_numbers"))
        let sequenceDefaults = try await PGRoles.grants(on: sequence, session: session)
        #expect(sequenceDefaults.map(\.privilege) == PGRoles.privileges(for: sequence, kind: .sequence, version: version))
        let sequenceGranted = sequenceDefaults + [PGGrant(grantee: grantee, privilege: "USAGE")]
        try await run(PGRoles.grantSQL(on: sequence, from: sequenceDefaults, to: sequenceGranted), in: database, on: session)
        #expect(held(try await PGRoles.grants(on: sequence, session: session)) == held(sequenceGranted))

        let schema = PGObjectRef.schema(database: database, name: "Sales")
        let schemaDefaults = try await PGRoles.grants(on: schema, session: session)
        #expect(held(schemaDefaults) == ["\(owner)/CREATE/false", "\(owner)/USAGE/false"])
        let schemaGranted = schemaDefaults + [PGGrant(grantee: grantee, privilege: "USAGE", isGrantable: true)]
        try await run(PGRoles.grantSQL(on: schema, from: schemaDefaults, to: schemaGranted), in: database, on: session)
        #expect(held(try await PGRoles.grants(on: schema, session: session)) == held(schemaGranted))

        // A database's defaults let PUBLIC connect and make temporary tables.
        let scratch = PGObjectRef.database(database)
        let databaseDefaults = try await PGRoles.grants(on: scratch, session: session)
        #expect(held(databaseDefaults).isSuperset(of: ["PUBLIC/CONNECT/false", "PUBLIC/TEMPORARY/false"]))
        let databaseGranted = databaseDefaults.filter { $0.id.text != "PUBLIC/TEMPORARY" } + [PGGrant(grantee: grantee, privilege: "CREATE")]
        try await run(PGRoles.grantSQL(on: scratch, from: databaseDefaults, to: databaseGranted), in: database, on: session)
        #expect(held(try await PGRoles.grants(on: scratch, session: session)) == held(databaseGranted))

        // Functions and types are named by OID, through DO blocks; a function can be named by its signature too.
        let oids = try await session.query("""
            SELECT '"Sales"."total%"(integer,date)'::regprocedure::oid AS function_oid, '"Sales".mood'::regtype::oid AS type_oid
            """, in: database)
        let oidRow = try #require(oids.rows.first)
        let functionOID = try #require(oids.value("function_oid", in: oidRow).flatMap { UInt32($0) })
        let typeOID = try #require(oids.value("type_oid", in: oidRow).flatMap { UInt32($0) })
        let function = PGObjectRef.function(database: database, oid: functionOID)
        let functionDefaults = try await PGRoles.grants(on: function, session: session)
        #expect(held(functionDefaults) == ["PUBLIC/EXECUTE/false", "\(owner)/EXECUTE/false"])
        let functionGranted = functionDefaults.filter { $0.grantee != "PUBLIC" } + [PGGrant(grantee: grantee, privilege: "EXECUTE", isGrantable: true)]
        try await run(PGRoles.grantSQL(on: function, from: functionDefaults, to: functionGranted), in: database, on: session)
        let functionGrants = try await PGRoles.grants(on: function, session: session)
        #expect(held(functionGrants) == held(functionGranted))
        let signature = PGFunction(schema: "Sales", name: "total%", oid: functionOID, kind: .function, arguments: "customer_id integer, since date",
                                   result: "integer", language: "sql")
        try await run(PGRoles.grantSQL(on: signature, from: functionGrants, to: functionDefaults), in: database, on: session)
        #expect(held(try await PGRoles.grants(on: function, session: session)) == held(functionDefaults))

        let type = PGObjectRef.type(database: database, oid: typeOID)
        let typeDefaults = try await PGRoles.grants(on: type, session: session)
        #expect(held(typeDefaults) == ["PUBLIC/USAGE/false", "\(owner)/USAGE/false"])
        let typeGranted = typeDefaults.filter { $0.grantee != "PUBLIC" } + [PGGrant(grantee: grantee, privilege: "USAGE")]
        try await run(PGRoles.grantSQL(on: type, from: typeDefaults, to: typeGranted), in: database, on: session)
        #expect(held(try await PGRoles.grants(on: type, session: session)) == held(typeGranted))
    }

    // MARK: Server Activity

    @Test("Activity lists another connection's pg_sleep, which cancelling stops; terminating closes a connection, and stopping one that's gone is false")
    func activityCancelAndTerminate() async throws {
        let session = try await PGLive.session()
        let database = session.profile.initialDatabase
        let sleeping = try await PGLive.session()
        let marker = Self.unique("puggledb_sleep")
        let sleeper = Task { try await sleeping.query("SELECT pg_sleep(60) AS \(marker)", in: database) }
        var found: PGActivity?
        #expect(try await Self.eventually {
            found = try await PGMonitoring.activity(session: session).first { $0.query.contains(marker) }
            return found?.state == "active" && found?.waitEvent == "Timeout: PgSleep"
        })
        let process = try #require(found)
        #expect(process.state == "active")
        #expect(process.backendType == "client backend")
        #expect(process.database == database)
        #expect(process.user == session.user)
        #expect(process.waitEvent == "Timeout: PgSleep")
        #expect(process.backendStart != nil && process.transactionStart != nil && process.queryStart != nil)
        #expect(process.blockedBy.isEmpty)

        // The process answering isn't listed; those running something come before idle and background ones.
        let listing = try await PGMonitoring.activity(session: session)
        #expect(!listing.contains { $0.state == "active" && $0.query.contains("FROM pg_catalog.pg_stat_activity a") })
        let running: Set<String> = ["active", "fastpath function call", "idle in transaction", "idle in transaction (aborted)"]
        let ranks = listing.map { $0.state.map { running.contains($0) ? 0 : 1 } ?? 2 }
        #expect(ranks == ranks.sorted())
        #expect(listing.contains { $0.backendType == "checkpointer" && $0.state == nil })

        #expect(try await PGMonitoring.stop(process.processID, terminating: false, session: session))
        let cancelled = await #expect(throws: PGError.self) { _ = try await sleeper.value }
        #expect(cancelled?.code == "57014")
        await sleeping.disconnect()

        let terminated = try await PGLive.session()
        let otherMarker = Self.unique("puggledb_sleep")
        let otherSleeper = Task { try await terminated.query("SELECT pg_sleep(60) AS \(otherMarker)", in: database) }
        var other: PGActivity?
        #expect(try await Self.eventually {
            other = try await PGMonitoring.activity(session: session).first { $0.query.contains(otherMarker) }
            return other != nil
        })
        let processID = try #require(other?.processID)
        #expect(try await PGMonitoring.stop(processID, terminating: true, session: session))
        await #expect(throws: (any Error).self) { _ = try await otherSleeper.value }
        #expect(try await Self.eventually { !(try await PGMonitoring.activity(session: session)).contains { $0.processID == processID } })
        #expect(try await PGMonitoring.stop(processID, terminating: true, session: session) == false)
        #expect(try await PGMonitoring.stop(processID, terminating: false, session: session) == false)
        await terminated.disconnect()
        await session.disconnect()
    }

    @Test("A query waiting for a lock is blocked by the lock's holder, and the locks name the table, from its database and another")
    func blockingAndLocks() async throws {
        try await PGLive.withScratchDatabase { session, database in
            _ = try await session.execute("CREATE TABLE ledger (id integer)", in: database)
            // A session on the server's first database, which connects to this one to name its table. It, the holder and
            // the waiter are closed before this database is dropped, which PostgreSQL 12 would otherwise refuse.
            let elsewhere = try await PGLive.session()
            let holder = try await PGLive.session(database: database)
            let waiter = try await PGLive.session(database: database)
            let holding = Task { try await holder.execute("BEGIN; LOCK TABLE ledger IN ACCESS EXCLUSIVE MODE; SELECT pg_sleep(60); COMMIT", in: database) }
            var waiting: Task<PGResult, any Error>?
            func finish() async {
                holding.cancel()
                waiting?.cancel()
                _ = try? await holding.value
                _ = try? await waiting?.value
                for opened in [elsewhere, holder, waiter] { await opened.disconnect() }
            }
            do {
                var holderID: Int32?
                #expect(try await Self.eventually {
                    holderID = try await PGMonitoring.locks(session: session).first {
                        $0.isGranted && $0.relation == "public.ledger" && $0.mode == "AccessExclusiveLock"
                    }?.processID
                    return holderID != nil
                })
                waiting = Task { try await waiter.query("SELECT count(*) FROM ledger", in: database) }
                var blocked: PGActivity?
                #expect(try await Self.eventually {
                    blocked = try await PGMonitoring.activity(session: session).first { $0.query.contains("FROM ledger") && !$0.blockedBy.isEmpty }
                    return blocked?.blockedBy == holderID.map { [$0] } && blocked?.waitEvent == "Lock: relation"
                })
                #expect(blocked?.blockedBy == holderID.map { [$0] })
                #expect(blocked?.waitEvent == "Lock: relation")
                let blockedID = try #require(blocked?.processID)

                // Asked from another database, the relation is named from its own.
                for locks in [try await PGMonitoring.locks(session: elsewhere), try await PGMonitoring.locks(session: session)] {
                    #expect(locks.contains {
                        $0.processID == blockedID && !$0.isGranted && $0.lockType == "relation" && $0.mode == "AccessShareLock"
                            && $0.relation == "public.ledger" && $0.database == database
                    })
                    #expect(locks.contains { $0.processID == holderID && $0.isGranted && $0.relation == "public.ledger" && $0.database == database })
                    #expect(locks.first?.isGranted == false)
                    #expect(Set(locks.map(\.id)).count == locks.count)
                }
                if let holderID { #expect(try await PGMonitoring.stop(holderID, terminating: true, session: session)) }
                #expect(try await waiting?.value.rows.first?.first == "0")
            } catch {
                await finish()
                throw error
            }
            await finish()
        }
    }

    // MARK: Statistics

    @Test("Two samples give rates, a sample to itself gives none, and neither does one across a reset")
    func samplesAndRates() async throws {
        // In a database of its own, whose statistics the reset clears, the session's first.
        try await PGLive.withScratchDatabase { session, database in
            // Backends send their counters about once a second, so each check waits for the ones it reads to arrive.
            var first = try await PGMonitoring.sample(session: session)
            #expect(try await Self.eventually {
                first = try await PGMonitoring.sample(session: session)
                return first.commits > 0 && first.blocksHit > 0 && first.connectionsByState["active", default: 0] >= 1
            })
            #expect(first.maxConnections > 0)
            #expect(first.commits > 0)
            #expect(first.blocksHit > 0)
            #expect(first.connectionsByState["active", default: 0] >= 1)
            #expect(PGMonitoring.rates(from: first, to: first) == nil)

            // No rates across a database dropped meanwhile (as other suites' scratch databases are), so those start over.
            var earlier = first
            var later = first
            var rates: PGServerRates?
            #expect(try await Self.eventually {
                for _ in 0..<5 { _ = try await session.query("SELECT count(*) FROM pg_catalog.pg_class", in: database) }
                later = try await PGMonitoring.sample(session: session)
                rates = PGMonitoring.rates(from: earlier, to: later)
                if rates == nil { earlier = later }
                return (rates?.transactions ?? 0) > 0 && (rates?.rowsRead ?? 0) > 0
            })
            #expect(later.time > earlier.time)
            if let ratio = rates?.cacheHitRatio { #expect((0...1).contains(ratio)) }
            #expect((rates?.rollbacks ?? -1) >= 0 && (rates?.rowsWritten ?? -1) >= 0 && (rates?.tempBytes ?? -1) >= 0)

            _ = try await session.query("SELECT pg_catalog.pg_stat_reset()", in: database)
            var reset = later
            #expect(try await Self.eventually {
                reset = try await PGMonitoring.sample(session: session)
                return reset.statsReset != later.statsReset
            })
            #expect(PGMonitoring.rates(from: later, to: reset) == nil)
        }
    }

    @Test("Table health counts a table's rows and maintenance, with its size; the settings are the server's, in name order")
    func tableStatisticsAndSettings() async throws {
        try await PGLive.withScratchDatabase { session, database in
            _ = try await session.execute("CREATE TABLE \"Order Lines\" (id integer PRIMARY KEY, note text)", in: database)
            // A backend sends its counts about once a second. Counts still held when VACUUM and ANALYZE set the live and
            // dead rows would be added on top (the server would then say 4 live and 1 dead), so the writes run on a
            // connection of their own, which sends them as it closes, and are waited for.
            let writer = try await session.openConnection(to: database)
            _ = try await writer.execute("INSERT INTO \"Order Lines\" SELECT g, 'note' FROM generate_series(1, 3) g")
            _ = try await writer.execute("DELETE FROM \"Order Lines\" WHERE id = 3")
            await writer.close()
            #expect(try await Self.eventually {
                let lines = try await PGMonitoring.tableStatistics(in: database, session: session).first { $0.table.name == "Order Lines" }
                return lines?.rowsInserted == 3 && lines?.rowsDeleted == 1
            })
            try await Self.run(["VACUUM \"Order Lines\"", "ANALYZE \"Order Lines\""], in: database, on: session)
            var found: PGTableStatistics?
            #expect(try await Self.eventually {
                found = try await PGMonitoring.tableStatistics(in: database, session: session).first { $0.table.name == "Order Lines" }
                guard let lines = found else { return false }
                return lines.lastVacuum != nil && lines.lastAnalyze != nil && lines.liveRows == 2 && lines.deadRows == 0
                    && lines.rowsInserted == 3 && lines.rowsDeleted == 1 && lines.totalSize > 0
            })
            let lines = try #require(found)
            #expect(lines.table == PGRelationRef(database: database, schema: "public", name: "Order Lines"))
            #expect(lines.liveRows == 2)
            #expect(lines.deadRows == 0)
            #expect(lines.rowsInserted == 3)
            #expect(lines.rowsDeleted == 1)
            #expect(lines.totalSize > 0)

            let settings = try await PGMonitoring.settings(session: session)
            let names = settings.map(\.name)
            #expect(names == names.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) })
            let maxConnections = try await PGMonitoring.sample(session: session).maxConnections
            #expect(settings.first { $0.name == "max_connections" }?.value == String(maxConnections))
            let buffers = try #require(settings.first { $0.name == "shared_buffers" })
            #expect(buffers.unit == "8kB")
            #expect(!buffers.category.isEmpty && !buffers.description.isEmpty && !buffers.source.isEmpty)
            #expect(settings.first { $0.name == "search_path" }?.unit == nil)
        }
    }

    // MARK: Query profiler

    @Test("The query profiler reads pg_stat_statements where it's installed and loaded, in every order, and resets it")
    func statementStatistics() async throws {
        try await PGLive.withScratchDatabase { session, database in
            #expect(try await PGMonitoring.hasStatementStatistics(in: database, session: session) == false)
            await #expect(throws: DatabaseError.self) {
                _ = try await PGMonitoring.statementStatistics(in: database, orderedBy: .totalTime, limit: 10, session: session)
            }
            _ = try await session.execute("CREATE EXTENSION pg_stat_statements", in: database)
            let libraries = try await session.query("SELECT pg_catalog.current_setting('shared_preload_libraries') AS libraries", in: database)
            let loaded = (libraries.rows.first?.first ?? nil)?.contains("pg_stat_statements") == true
            #expect(try await PGMonitoring.hasStatementStatistics(in: database, session: session) == loaded)
            guard loaded else { return }

            try await PGMonitoring.resetStatementStatistics(in: database, session: session)
            let table = Self.unique("profiled")
            _ = try await session.execute("CREATE TABLE \(table) (id integer)", in: database)
            for _ in 0..<3 { _ = try await session.query("SELECT count(*) FROM \(table)", in: database) }
            // The extension counts a statement as it ends; this waits for every number it then checks all the same. It
            // keeps 5,000 statements unless told otherwise, so asking for 10,000 finds this one among other suites'.
            var statements: [PGStatementStatistics] = []
            var found: PGStatementStatistics?
            #expect(try await Self.eventually {
                statements = try await PGMonitoring.statementStatistics(in: database, orderedBy: .calls, limit: 10_000, session: session)
                found = statements.first { $0.query.hasPrefix("SELECT") && $0.query.contains("FROM \(table)") }
                guard let profiled = found else { return false }
                return profiled.calls == 3 && profiled.rows == 3 && profiled.totalTime > 0 && profiled.meanTime > 0
                    && profiled.maxTime >= profiled.meanTime
            })
            let profiled = try #require(found)
            #expect(profiled.calls == 3)
            #expect(profiled.rows == 3)
            #expect(profiled.database == database)
            #expect(profiled.user == session.user)
            #expect(profiled.totalTime > 0 && profiled.meanTime > 0 && profiled.maxTime >= profiled.meanTime)
            #expect(profiled.queryID != 0)
            #expect(Set(statements.map(\.id)).count == statements.count)

            for order in PGMonitoring.StatementOrder.allCases {
                let ordered = try await PGMonitoring.statementStatistics(in: database, orderedBy: order, limit: 5, session: session)
                #expect(!ordered.isEmpty && ordered.count <= 5)
                let measures: [Double] = ordered.map { statement in
                    switch order {
                    case .totalTime: statement.totalTime
                    case .calls: Double(statement.calls)
                    case .meanTime: statement.meanTime
                    case .maxTime: statement.maxTime
                    case .rows: Double(statement.rows)
                    }
                }
                #expect(measures == measures.sorted(by: >), "ordered by \(order)")
            }

            try await PGMonitoring.resetStatementStatistics(in: database, session: session)
            #expect(try await Self.eventually {
                let afterReset = try await PGMonitoring.statementStatistics(in: database, orderedBy: .calls, limit: 10_000, session: session)
                return !afterReset.contains { $0.query.contains("FROM \(table)") }
            })
        }
    }

    // MARK: Maintenance

    @Test("Every maintenance statement runs, and TRUNCATE … RESTART IDENTITY CASCADE empties the tables that refer and numbers from 1 again")
    func maintenance() async throws {
        try await PGLive.withScratchDatabase { session, database in
            try await Self.run([
                "CREATE TABLE customers (id integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY, name text)",
                "CREATE TABLE orders (id integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY, customer_id integer REFERENCES customers)",
                "CREATE INDEX orders_customer ON orders (customer_id)",
                "INSERT INTO customers (name) VALUES ('Ann'), ('Bo')",
                "INSERT INTO orders (customer_id) VALUES (1), (2), (2)",
                "CREATE MATERIALIZED VIEW order_counts AS SELECT customer_id, count(*) AS orders FROM orders GROUP BY customer_id",
                "CREATE UNIQUE INDEX order_counts_customer ON order_counts (customer_id)",
            ], in: database, on: session)
            let customers = PGRelationRef(database: database, schema: "public", name: "customers")
            let orders = PGRelationRef(database: database, schema: "public", name: "orders")
            let counts = PGRelationRef(database: database, schema: "public", name: "order_counts")
            var statements = [
                PGMaintenance.vacuumSQL(orders, full: false, analyze: false),
                PGMaintenance.vacuumSQL(orders, full: true, analyze: true, freeze: true, verbose: true),
                PGMaintenance.vacuumSQL(nil, full: false, analyze: true),
                PGMaintenance.analyzeSQL(orders),
                PGMaintenance.analyzeSQL(nil),
                PGMaintenance.refreshSQL(counts, concurrently: false),
                PGMaintenance.refreshSQL(counts, concurrently: true),
            ]
            for concurrently in [false, true] {
                statements += [
                    PGMaintenance.reindexSQL(.relation(orders), concurrently: concurrently),
                    PGMaintenance.reindexSQL(.relation(counts), concurrently: concurrently),
                    PGMaintenance.reindexSQL(.index(orders, name: "orders_customer"), concurrently: concurrently),
                    PGMaintenance.reindexSQL(.schema(database: database, name: "public"), concurrently: concurrently),
                    PGMaintenance.reindexSQL(.database(database), concurrently: concurrently),
                ]
            }
            statements.append(PGMaintenance.truncateSQL([customers], restartIdentity: true, cascade: true))
            try await Self.run(statements, in: database, on: session)
            let numbered = try await session.query("INSERT INTO customers (name) VALUES ('Cy') RETURNING id", in: database)
            #expect(numbered.rows.first?.first == "1")
            let left = try await session.query("SELECT count(*) AS orders FROM orders", in: database)
            #expect(left.rows.first?.first == "0")
        }
    }
}
