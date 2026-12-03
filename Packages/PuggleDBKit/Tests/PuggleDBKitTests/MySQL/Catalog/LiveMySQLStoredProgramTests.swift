import Foundation
import Testing
@testable import PuggleDBKit

/// Procedures, functions and triggers edited on every live server the run started, in scratch databases: read back as
/// they were written, made again with what the server kept with them, and still there when MySQL refuses the new one.
/// The account one test grants privileges to is its own (`puggledb_t_routines_…`), dropped in every case, its grants
/// with it.
@Suite("Live: MySQL stored programs", .enabled(if: MySQLLive.isAvailable), .inTurns, .timeLimit(.minutes(3)))
struct LiveMySQLStoredProgramTests {
    static let servers = MySQLLive.Server.allCases

    /// What `error` says the edit left; nil when it’s another error.
    static func outcome(of edit: MySQLStoredProgramEdit, session: any MySQLSession) async -> MySQLStoredProgramEditError? {
        do {
            try await edit.run(session: session)
            return nil
        } catch {
            return error as? MySQLStoredProgramEditError
        }
    }

    @Test("A procedure reads back as it was written, and an edit keeps its SQL mode, comments and place: catches a procedure that comes back in another mode, or not at all", arguments: servers)
    func procedures(_ server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLLive.withScratchDatabase("routines", on: server) { session, database in
            let dialect = MySQLDialect(server: session.server)
            let reader = MySQLCatalogReader(server: session.server)
            // Made under another SQL mode than the session’s, as another client may.
            let maker = try await session.openConnection(to: database)
            _ = try await maker.execute("SET SESSION sql_mode = 'ANSI_QUOTES,STRICT_TRANS_TABLES'")
            _ = try await maker.execute("""
                CREATE PROCEDURE p(IN a INT, -- how many
                  INOUT "b c" VARCHAR(20) CHARACTER SET latin1 COLLATE latin1_bin, OUT c ENUM('x','y,z')) COMMENT 'it''s' READS SQL DATA
                BEGIN
                  SET "b c" = CONCAT("b c", a); -- "quoted"
                  SET c = 'x';
                END
                """)
            await maker.close()
            let routine = RelationalRoutine(database: database, schema: "", name: "p", routineID: "PROCEDURE", kind: .procedure)
            func definition(_ name: String = "p") async throws -> MySQLRoutineDefinition {
                try await reader.routineDefinition(RelationalRoutine(database: database, schema: "", name: name, routineID: "PROCEDURE", kind: .procedure), session: session)
            }
            let first = try await definition()
            #expect(first.draft.parameters.map(\.mode) == ["IN", "INOUT", "OUT"] && first.draft.parameters.map(\.name) == ["a", "b c", "c"])
            #expect(first.draft.parameters[1].type == "VARCHAR(20) CHARACTER SET latin1 COLLATE latin1_bin" && first.draft.parameters[2].type == "ENUM('x','y,z')")
            #expect(first.sqlMode.contains("ANSI_QUOTES") && first.draft.comment == "it's" && first.draft.body.hasSuffix("END") && first.definer == session.server.currentUser)
            #expect(first.grants == [], "\(String(describing: first.grants))")

            var changed = first.draft
            changed.body = changed.body.replacingOccurrences(of: "SET c = 'x';", with: "SET c = 'y,z';")
            let edit = dialect.editRoutine(first, to: changed)
            #expect(edit.way == .replace && edit.setup.contains { $0.contains("ANSI_QUOTES") })
            try await edit.run(session: session)
            let second = try await definition()
            #expect(second.sqlMode == first.sqlMode && second.draft == changed && second.createStatement.contains("-- how many"), "\(second.createStatement)")
            let called = try await session.openConnection(to: database)
            _ = try await called.execute("SET @b = 'n'")
            _ = try await called.execute("CALL p(3, @b, @c)")
            #expect(try await called.query("SELECT @b, @c").rows.first == ["n3", "y,z"])
            await called.close()

            // A mistake drops nothing.
            var wrong = second.draft
            wrong.body = "BEGIN\n  SELEC 1;\nEND"
            let refused = await Self.outcome(of: dialect.editRoutine(second, to: wrong), session: session)
            #expect(refused?.outcome == .untouched && refused?.reason.contains("syntax") == true, "\(String(describing: refused))")
            #expect(try await definition().draft == second.draft)

            // Only characteristics: altered in place.
            let created = try await reader.routineInfo(routine, session: session).created
            var characteristics = second.draft
            characteristics.comment = "changed"
            characteristics.securityType = "INVOKER"
            let alter = dialect.editRoutine(second, to: characteristics)
            #expect(alter.way == .alter)
            try await alter.run(session: session)
            let third = try await definition()
            #expect(third.draft.comment == "changed" && third.draft.securityType == "INVOKER" && third.draft.body == second.draft.body)
            #expect(try await reader.routineInfo(routine, session: session).created == created)

            // A new name, and a new parameter.
            var renamed = third.draft
            renamed.name = "q"
            renamed.parameters.append(MySQLRoutineParameter(position: 4, mode: "IN", name: "d", type: "BIGINT UNSIGNED"))
            try await dialect.editRoutine(third, to: renamed).run(session: session)
            let fourth = try await definition("q")
            #expect(fourth.draft.parameters.last?.name == "d" && fourth.sqlMode == first.sqlMode)
            await #expect(throws: (any Error).self) { try await definition("p") }

            // Someone changes it meanwhile: theirs stays.
            _ = try await session.execute("ALTER PROCEDURE q COMMENT 'someone else'", in: database)
            var late = fourth.draft
            late.body = "BEGIN\n  SET c = 'x';\nEND"
            let overtaken = await Self.outcome(of: dialect.editRoutine(fourth, to: late), session: session)
            #expect(overtaken?.outcome == .untouched && overtaken?.reason.contains("was changed") == true, "\(String(describing: overtaken))")
            #expect(try await definition("q").draft.comment == "someone else")
        }
    }

    @Test("Privileges granted on a procedure are granted again when an edit remakes it: catches accounts that lose EXECUTE", arguments: servers)
    func privileges(_ server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLLive.withScratchDatabase("routines", on: server) { session, database in
            let account = MySQLAccountName(user: "puggledb_t_routines_" + String(format: "%08x", UInt32.random(in: 0...UInt32.max)))
            let password = MySQLAccounts.generatePassword()
            _ = try await session.execute("CREATE USER \(account.sqlName) IDENTIFIED BY '\(password)'", in: "")
            do {
                _ = try await session.execute("CREATE PROCEDURE p() SELECT 1", in: database)
                _ = try await session.execute("GRANT EXECUTE ON PROCEDURE p TO \(account.sqlName) WITH GRANT OPTION", in: database)
                let reader = MySQLCatalogReader(server: session.server)
                let routine = RelationalRoutine(database: database, schema: "", name: "p", routineID: "PROCEDURE", kind: .procedure)
                let definition = try await reader.routineDefinition(routine, session: session)
                let granted = definition.grants?.first { $0.grantee == account }
                #expect(granted?.privileges == ["EXECUTE"] && granted?.withGrantOption == true, "\(String(describing: definition.grants))")
                var draft = definition.draft
                draft.body = "SELECT 2"
                let edit = MySQLDialect(server: session.server).editRoutine(definition, to: draft)
                #expect(edit.dropped?.contains("GRANT EXECUTE ON PROCEDURE") == true)
                try await edit.run(session: session)
                let after = try await reader.routineDefinition(routine, session: session)
                let again = after.grants?.first { $0.grantee == account }
                #expect(after.draft.body == "SELECT 2" && again?.privileges == ["EXECUTE"] && again?.withGrantOption == true, "\(String(describing: after.grants))")
            } catch {
                _ = try? await session.execute("DROP USER IF EXISTS \(account.sqlName)", in: "")
                throw error
            }
            _ = try await session.execute("DROP USER IF EXISTS \(account.sqlName)", in: "")
        }
    }

    @Test("Privileges on a procedure whose own, database’s and account’s names aren’t ASCII, a long one too, are read by those names, granted again by an edit and taken away: catches accounts that lose EXECUTE because MySQL writes those names down wrongly", arguments: servers)
    func privilegesOutsideASCII(_ server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLLive.withScratchDatabase("routines", on: server) { session, scratch in
            let database = scratch + "_été"
            let account = MySQLAccountName(user: "puggledb_t_routines_é" + String(format: "%08x", UInt32.random(in: 0...UInt32.max)))
            let password = MySQLAccounts.generatePassword()
            func cleanUp() async {
                _ = try? await session.execute("DROP USER IF EXISTS \(account.sqlName)", in: "")
                _ = try? await session.execute("DROP DATABASE IF EXISTS \(MySQLServerAdmin.quote(database))", in: "")
            }
            do {
                _ = try await session.execute("CREATE DATABASE \(MySQLServerAdmin.quote(database))", in: "")
                _ = try await session.execute("CREATE USER \(account.sqlName) IDENTIFIED BY '\(password)'", in: "")
                let reader = MySQLCatalogReader(server: session.server)
                // MySQL has the second one’s name, 85 bytes, cut at 64.
                for name in ["prix_café", "prix_" + String(repeating: "é", count: 40)] {
                    _ = try await session.execute("CREATE PROCEDURE \(MySQLServerAdmin.quote(name))() SELECT 1", in: database)
                    let level = MySQLPrivilegeLevel.procedure(database: database, name: name)
                    let wanted = [MySQLGrant(grantee: account, level: level, privileges: ["EXECUTE"], withGrantOption: true)]
                    func granted() async throws -> [MySQLGrant] {
                        try await MySQLAccounts.grants(on: level, session: session).map { MySQLGrant(grantee: $0.grantee, level: $0.level, privileges: $0.privileges, withGrantOption: $0.withGrantOption) }
                    }
                    try await MySQLAccounts.grantChanges(for: account, from: [], to: wanted, server: session.server).apply(session: session)
                    #expect(try await granted() == wanted)
                    if name.utf8.count <= 64 { #expect(try await MySQLAccounts.grants(for: account, session: session).map(\.level) == [level]) }

                    let routine = RelationalRoutine(database: database, schema: "", name: name, routineID: "PROCEDURE", kind: .procedure)
                    let definition = try await reader.routineDefinition(routine, session: session)
                    #expect(definition.grants?.map(\.grantee) == [account], "\(String(describing: definition.grants))")
                    var draft = definition.draft
                    draft.body = "SELECT 2"
                    try await MySQLDialect(server: session.server).editRoutine(definition, to: draft).run(session: session)
                    #expect(try await granted() == wanted)
                    #expect(try await reader.routineDefinition(routine, session: session).draft.body == "SELECT 2")

                    try await MySQLAccounts.grantChanges(for: account, from: wanted, to: [], server: session.server).apply(session: session)
                    #expect(try await granted().isEmpty)
                }
            } catch {
                await cleanUp()
                throw error
            }
            await cleanUp()
        }
    }

    @Test("A trigger keeps its place when it’s edited, and one MySQL refuses to make again is put back there: catches a lost trigger, or one that fires in another order", arguments: servers)
    func triggers(_ server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLLive.withScratchDatabase("routines", on: server) { session, database in
            let table = RelationalObjectRef(database: database, schema: "", name: "items")
            _ = try await session.execute("CREATE TABLE items (id INT PRIMARY KEY, steps VARCHAR(40) NOT NULL DEFAULT '')", in: database)
            for name in ["t1", "t2", "t3"] {
                _ = try await session.execute("CREATE TRIGGER \(name) BEFORE INSERT ON items FOR EACH ROW SET NEW.steps = CONCAT(NEW.steps, '\(name) ')", in: database)
            }
            let dialect = MySQLDialect(server: session.server)
            let reader = MySQLCatalogReader(server: session.server)
            let second = try await reader.triggerDefinition("t2", on: table, session: session)
            #expect(second.draft.order == .follows("t1") && second.others.map(\.name) == ["t1", "t3"])
            var changed = second.draft
            changed.body = "BEGIN SET NEW.steps = CONCAT(NEW.steps, 'two '); END"
            try await dialect.editTrigger(second, to: changed).run(session: session)
            _ = try await session.execute("INSERT INTO items (id) VALUES (1)", in: database)
            #expect(try await session.query("SELECT steps FROM items WHERE id = 1", in: database).rows.first == ["t1 two t3 "])

            // MySQL finds an unknown column only as it makes the trigger: the old one is put back in its place.
            let first = try await reader.triggerDefinition("t1", on: table, session: session)
            #expect(first.draft.order == .precedes("t2"))
            var unknown = first.draft
            unknown.body = "SET NEW.nothing = 1"
            let failure = await Self.outcome(of: dialect.editTrigger(first, to: unknown), session: session)
            #expect(failure?.outcome == .putBack(madeForYou: false) && failure?.errorDescription?.contains("nothing") == true, "\(String(describing: failure))")
            #expect(try await reader.triggers(in: database, table: "items", session: session).map(\.name) == ["t1", "t2", "t3"])
            // A typo it finds first drops nothing.
            var typo = first.draft
            typo.body = "SETT NEW.steps = ''"
            #expect(await Self.outcome(of: dialect.editTrigger(first, to: typo), session: session)?.outcome == .untouched)
            _ = try await session.execute("INSERT INTO items (id) VALUES (2)", in: database)
            #expect(try await session.query("SELECT steps FROM items WHERE id = 2", in: database).rows.first == ["t1 two t3 "])

            // The trigger its place is written from has gone: it’s still there.
            let third = try await reader.triggerDefinition("t3", on: table, session: session)
            #expect(third.draft.order == .follows("t2"))
            _ = try await session.execute("DROP TRIGGER t2", in: database)
            var orphan = third.draft
            orphan.body = "SET NEW.steps = ''"
            let orphaned = await Self.outcome(of: dialect.editTrigger(third, to: orphan), session: session)
            #expect(orphaned?.outcome == .untouched || orphaned?.outcome == .putBack(madeForYou: false), "\(String(describing: orphaned))")
            #expect(try await reader.triggers(in: database, table: "items", session: session).map(\.name) == ["t1", "t3"])
            _ = try await session.execute("INSERT INTO items (id) VALUES (3)", in: database)
            #expect(try await session.query("SELECT steps FROM items WHERE id = 3", in: database).rows.first == ["t1 t3 "])
        }
    }

    @Test("With the binary log on, an ordinary account is told what making a function or trigger needs before anything is dropped, and MySQL’s own check keeps a trigger it may drop but not make: catches a trigger nobody can put back", arguments: servers)
    func ordinaryAccount(_ server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        let facts = try await MySQLLive.facts(of: server)
        try await MySQLLive.withScratchDatabase("routines", on: server) { session, database in
            let mine = try await MySQLStoredProgramRules.read(session: session)
            #expect(mine.restrictsCreators == facts.functionsNeedSuper && mine.creatorRefusal(of: .function) == nil)
            let unsafe = MySQLRoutineDraft(database: database, name: "f", kind: .function, body: "RETURN 1")
            #expect((mine.characteristicsRefusal(of: unsafe) != nil) == facts.functionsNeedSuper)
            guard facts.functionsNeedSuper, let limited = try await MySQLLive.limitedSession(for: server, database: database) else { return }
            do {
                let rules = try await MySQLStoredProgramRules.read(session: limited)
                #expect(rules.creatorRefusal(of: .function)?.contains("SUPER") == true && rules.creatorRefusal(of: .procedure) == nil)
                _ = try await session.execute("CREATE TABLE items (id INT PRIMARY KEY)", in: database)
                _ = try await session.execute("CREATE TRIGGER t BEFORE INSERT ON items FOR EACH ROW SET NEW.id = NEW.id", in: database)
                let reader = MySQLCatalogReader(server: limited.server)
                let table = RelationalObjectRef(database: database, schema: "", name: "items")
                let definition = try await reader.triggerDefinition("t", on: table, session: limited)
                var draft = definition.draft
                draft.body = "SET NEW.id = NEW.id + 1"
                let failure = await Self.outcome(of: MySQLDialect(server: limited.server).editTrigger(definition, to: draft), session: limited)
                #expect(failure?.outcome == .untouched && failure?.reason.contains("SUPER") == true, "\(String(describing: failure))")
                #expect(try await reader.triggers(in: database, table: "items", session: limited).map(\.name) == ["t"])
            } catch {
                await limited.disconnect()
                throw error
            }
            await limited.disconnect()
        }
    }
}
