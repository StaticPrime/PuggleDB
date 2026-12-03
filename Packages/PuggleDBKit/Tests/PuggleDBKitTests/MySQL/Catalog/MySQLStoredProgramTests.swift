import Foundation
import Testing
@testable import PuggleDBKit

/// Editing procedures, functions and triggers against a scripted server: definitions read back as they’re written, what
/// an edit runs and shows, and what’s kept when MySQL refuses it.
@Suite("MySQL stored programs", .timeLimit(.minutes(1)))
struct MySQLStoredProgramTests {
    typealias Fake = MySQLCatalogFake

    /// MySQL 8.4.13, signed in as admin@%, in the sample modes.
    static let mode = "STRICT_TRANS_TABLES"
    static let server = MySQLServerInfo(versionString: "8.4.13", sqlMode: mode, currentUser: "admin@%")
    static let dialect = MySQLDialect(server: server)
    static let items = RelationalObjectRef(database: "shop", schema: "", name: "items")

    /// `SHOW CREATE PROCEDURE` as MySQL 8.4 and 26.10 write it: the parameters as they were typed, comments included.
    static let procedureText = """
        CREATE DEFINER=`admin`@`%` PROCEDURE `p1`(IN a INT /* first, one */ , INOUT `b c` VARCHAR(20) CHARACTER SET latin1 COLLATE latin1_bin,
           OUT c ENUM('x','y,z') )
            READS SQL DATA
            SQL SECURITY INVOKER
            COMMENT 'it''s a "comment"\\nsecond \\\\ line'
        BEGIN
          -- inner
          SELECT a; SELECT 2;
        END
        """
    static let functionText = """
        CREATE DEFINER=`app`@`%` FUNCTION `f1`(x VARCHAR(10)) RETURNS varchar(30) CHARSET utf8mb4 COLLATE utf8mb4_bin
            NO SQL
            DETERMINISTIC
        RETURN CONCAT(x, 'é')
        """
    static let triggerText = "CREATE DEFINER=`app`@`%` TRIGGER `t2` BEFORE INSERT ON `items` FOR EACH ROW BEGIN SET NEW.n = 2; SET @x = 1; END"

    static func procedure(_ name: String = "p1") -> RelationalRoutine {
        RelationalRoutine(database: "shop", schema: "", name: name, routineID: "PROCEDURE", kind: .procedure)
    }

    /// A definition of `p`, made for `definer`, with a one-statement body.
    static func definition(definer: String = "admin@%", sqlMode: String = mode, collation: String? = "utf8mb4_0900_ai_ci", grants: [MySQLGrant]? = [],
                           securityType: String = "DEFINER") -> MySQLRoutineDefinition {
        let parameters = [MySQLRoutineParameter(position: 1, mode: "IN", name: "pid", type: "INT")]
        let draft = MySQLRoutineDraft(database: "shop", name: "p", parameters: parameters, dataAccess: "READS SQL DATA", securityType: securityType,
                                      body: "SELECT pid", written: .init(text: "IN pid INT -- which", parameters: parameters))
        let account = definer.split(separator: "@").map(String.init)
        return MySQLRoutineDefinition(draft: draft, definer: definer, sqlMode: sqlMode, collation: collation,
                                      createStatement: "CREATE DEFINER=`\(account[0])`@`\(account[1])` PROCEDURE `p`(IN pid INT -- which\n)\n    READS SQL DATA\nSELECT pid",
                                      grants: grants)
    }

    // MARK: Reading

    @Test("A routine’s definition gives back its parameters with their kinds, names and whole types, what it returns, and its body, commas and comments in the list left alone: catches a lost character set, or a body cut at BEGIN")
    func readsRoutines() throws {
        let procedure = try #require(MySQLStoredProgramText.routine(Self.procedureText, sqlMode: Self.mode))
        #expect(procedure.parameters == [
            MySQLRoutineParameter(position: 1, mode: "IN", name: "a", type: "INT"),
            MySQLRoutineParameter(position: 2, mode: "INOUT", name: "b c", type: "VARCHAR(20) CHARACTER SET latin1 COLLATE latin1_bin"),
            MySQLRoutineParameter(position: 3, mode: "OUT", name: "c", type: "ENUM('x','y,z')"),
        ])
        #expect(procedure.parameterList.hasPrefix("IN a INT /* first, one */") && procedure.returns == nil)
        #expect(procedure.body == "BEGIN\n  -- inner\n  SELECT a; SELECT 2;\nEND")
        let function = try #require(MySQLStoredProgramText.routine(Self.functionText, sqlMode: Self.mode))
        #expect(function.parameters == [MySQLRoutineParameter(position: 1, mode: "IN", name: "x", type: "VARCHAR(10)")])
        #expect(function.returns == "varchar(30) CHARSET utf8mb4 COLLATE utf8mb4_bin" && function.body == "RETURN CONCAT(x, 'é')")
        let none = try #require(MySQLStoredProgramText.routine("CREATE DEFINER=`a`@`%` PROCEDURE `p`()\nSELECT 1", sqlMode: ""))
        #expect(none.parameters.isEmpty && none.parameterList.isEmpty && none.body == "SELECT 1")
        let returns = ["enum('a','b)') CHARSET utf8mb4", "decimal(10,2) unsigned", "double", "bigint unsigned", "tinyint(1)", "point"]
        for type in returns {
            let read = MySQLStoredProgramText.routine("CREATE DEFINER=`a`@`%` FUNCTION `f`() RETURNS \(type)\n    READS SQL DATA\nBEGIN RETURN NULL; END", sqlMode: "")
            #expect(read?.returns == type && read?.body == "BEGIN RETURN NULL; END", "\(type)")
        }
        // An account named like a routine, and names quoted with double quotes in a routine made under ANSI_QUOTES.
        let ansi = MySQLStoredProgramText.routine("CREATE DEFINER=\"function\"@\"%\" PROCEDURE \"p\"(IN \"my id\" INT)\nSELECT \"my id\" FROM t", sqlMode: "ANSI_QUOTES")
        #expect(ansi?.parameters.first?.name == "my id" && ansi?.body == "SELECT \"my id\" FROM t")
        #expect(MySQLStoredProgramText.routine("CREATE TABLE t (id INT)", sqlMode: "") == nil)
    }

    @Test("A trigger’s definition gives back its body, whether or not it names the trigger it follows: catches FOLLOWS left in the body")
    func readsTriggers() {
        let plain = MySQLStoredProgramText.trigger(Self.triggerText, sqlMode: Self.mode)
        #expect(plain?.body == "BEGIN SET NEW.n = 2; SET @x = 1; END" && plain?.header.hasSuffix("FOR EACH ROW") == true)
        let ordered = MySQLStoredProgramText.trigger("CREATE DEFINER=`a`@`%` TRIGGER `for each` AFTER UPDATE ON `row` FOR EACH ROW PRECEDES `t1` SET @x = 1", sqlMode: "")
        #expect(ordered?.body == "SET @x = 1" && ordered?.header.hasSuffix("FOR EACH ROW") == true)
        #expect(MySQLStoredProgramText.trigger("CREATE DEFINER=`a`@`%` PROCEDURE `p`() SELECT 1", sqlMode: "") == nil)
    }

    /// Privileges on the procedure p1, as `mysql.procs_priv` has them.
    static func granted(_ privileges: String, by grantor: String = "admin@localhost") -> [RelationalEvent] {
        Fake.rows(["User", "Host", "Db", "Routine_name", "Routine_type", "Grantor", "Proc_priv"], [["app", "%", "shop", "p1", "PROCEDURE", grantor, privileges]])
    }

    /// A server that has the procedure p1, and takes what an edit of it runs.
    static func session(_ text: String?, language: String = "SQL", grants: [RelationalEvent]) -> CatalogMySQLSession {
        let row: [String: String?] = ["name": "p1", "routine_type": "PROCEDURE", "comment": "it's a \"comment\"", "definer": "app@%", "security_type": "INVOKER",
                                      "is_deterministic": "NO", "data_access": "READS SQL DATA", "sql_mode": "ANSI_QUOTES", "language": language]
        let show = Fake.rows(["Procedure", "sql_mode", "Create Procedure", "character_set_client", "collation_connection", "Database Collation"],
                             [["p1", "ANSI_QUOTES", text, "utf8mb4", "utf8mb4_unicode_ci", "utf8mb4_0900_ai_ci"]])
        let rules: [Fake.Rule] = [
            .init("FROM information_schema.ROUTINES", Fake.table([row])),
            .init("FROM information_schema.PARAMETERS", Fake.empty()),
            .init("SHOW CREATE PROCEDURE `shop`.`p1`", show),
            .init("FROM mysql.procs_priv", grants),
            .init("SET SESSION", Fake.ok), .init("CREATE DEFINER", Fake.ok), .init("DROP PROCEDURE", Fake.ok), .init("GRANT", Fake.ok),
        ]
        return CatalogMySQLSession(base: Fake.session(server: server, rules: rules), server: server)
    }

    @Test("The catalog reads a routine to edit with its definer, SQL mode and the privileges on it, says when the account may not see it, and leaves one in another language alone: catches an Edit sheet over a hidden definition")
    func definitions() async throws {
        func session(_ text: String?, language: String = "SQL", grants: [RelationalEvent]) -> CatalogMySQLSession { Self.session(text, language: language, grants: grants) }
        let granted = Self.granted("Execute,Grant")
        let reader = MySQLCatalogReader(server: Self.server)
        let read = try await reader.routineDefinition(Self.procedure(), session: session(Self.procedureText, grants: granted))
        #expect(read.definer == "app@%" && read.sqlMode == "ANSI_QUOTES" && read.collation == "utf8mb4_unicode_ci" && read.draft.securityType == "INVOKER")
        #expect(read.draft.parameters.map(\.mode) == ["IN", "INOUT", "OUT"] && read.draft.dataAccess == "READS SQL DATA" && read.draft.comment.contains("\"comment\""))
        #expect(read.grants == [MySQLGrant(grantee: MySQLAccountName(user: "app"), level: .procedure(database: "shop", name: "p1"), privileges: ["EXECUTE"],
                                           withGrantOption: true, grantor: "admin@localhost")])
        let denied = Fake.error(1142, "SELECT command denied to user 'app'@'localhost' for table 'procs_priv'", sqlState: "42000")
        let unread = try await reader.routineDefinition(Self.procedure(), session: session(Self.procedureText, grants: denied))
        #expect(unread.grants == nil)
        await #expect(throws: MySQLCatalogError.self) { try await reader.routineDefinition(Self.procedure(), session: session(nil, grants: granted)) }
        do {
            _ = try await reader.routineDefinition(Self.procedure(), session: session(Self.procedureText, language: "JAVASCRIPT", grants: granted))
            Issue.record("a routine in another language was read")
        } catch {
            #expect(error.localizedDescription.contains("JAVASCRIPT"))
        }

        func trigger(_ name: String, _ order: Int, timing: String = "BEFORE") -> [String: String?] {
            ["name": name, "table_name": "items", "event": "INSERT", "timing": timing, "action_order": String(order), "body": "SET @x = 1", "definer": "app@%", "sql_mode": Self.mode]
        }
        let triggers = Fake.session(server: Self.server, rules: [
            .init("FROM information_schema.TRIGGERS", Fake.table([trigger("t1", 1), trigger("t2", 2), trigger("t3", 3), trigger("late", 1, timing: "AFTER")])),
            .init("SHOW CREATE TRIGGER", respond: { sql, _ in
                Fake.showCreateTrigger("t", Self.triggerText.replacingOccurrences(of: "t2", with: sql.contains("`t1`") ? "t1" : "t2"))
            }),
        ])
        let second = try await reader.triggerDefinition("t2", on: Self.items, session: triggers)
        #expect(second.draft.order == .follows("t1") && second.draft.body == "BEGIN SET NEW.n = 2; SET @x = 1; END" && second.others.map(\.name) == ["t1", "t3", "late"])
        let first = try await reader.triggerDefinition("t1", on: Self.items, session: triggers)
        #expect(first.draft.order == .precedes("t2"))
        let alone = try await reader.triggerDefinition("late", on: Self.items, session: triggers)
        #expect(alone.draft.order == nil && alone.draft.timing == "AFTER")
        await #expect(throws: RelationalStatementError.self) { try await reader.triggerDefinition("gone", on: Self.items, session: triggers) }
    }

    // MARK: Drafts

    @Test("A parameter list is written as the server has it until its parameters change, and a header and a body make the statement: catches comments lost from a list nobody changed")
    func writtenParameters() {
        var draft = Self.definition().draft
        #expect(draft.statement(server: Self.server).contains("PROCEDURE `shop`.`p`(IN pid INT -- which\n)"))
        #expect(draft.statement(server: Self.server) == draft.header(server: Self.server) + "SELECT pid")
        draft.parameters.append(MySQLRoutineParameter(position: 2, mode: "OUT", name: "n", type: "BIGINT"))
        #expect(draft.statement(server: Self.server).contains("(IN `pid` INT, OUT `n` BIGINT)"))
        let trigger = MySQLTriggerDraft(table: Self.items, name: "t", order: .precedes("t1"), body: "SET @x = 1;")
        #expect(trigger.statement == trigger.header + "SET @x = 1" && trigger.header.hasSuffix("FOR EACH ROW PRECEDES `t1`\n"))
    }

    @Test("A list that ends in a line comment still closes: catches a parenthesis the comment swallows")
    func writtenListEndingInAComment() throws {
        // What the server keeps between the parentheses can end in a comment: its line break ends it.
        let text = "CREATE DEFINER=`admin`@`%` PROCEDURE `p`(\n  IN a INT, -- the first\n  IN b INT -- the second\n)\nSELECT a + b"
        let read = try #require(MySQLStoredProgramText.routine(text, sqlMode: ""))
        let draft = MySQLRoutineDraft(database: "shop", name: "p", parameters: read.parameters, body: read.body,
                                      written: .init(text: read.parameterList, parameters: read.parameters))
        let statement = draft.statement(server: Self.server)
        let again = try #require(MySQLStoredProgramText.routine(statement, sqlMode: ""))
        #expect(again.parameters == read.parameters && again.body == "SELECT a + b", "\(statement)")
    }

    @Test("What MySQL wouldn’t take is said before it’s sent: names, parameters, types, an empty body, several statements, DELIMITER lines, a function without RETURN, a trigger without a table: catches a syntax error nobody can place")
    func problems() {
        func problem(_ change: (inout MySQLRoutineDraft) -> Void, kind: RelationalRoutine.Kind = .procedure) -> String? {
            var draft = MySQLRoutineDraft(database: "shop", name: "p", kind: kind, parameters: [MySQLRoutineParameter(position: 1, mode: "IN", name: "a", type: "INT")],
                                          returns: "INT", body: kind == .procedure ? "SELECT a" : "RETURN a")
            change(&draft)
            return draft.problem(server: Self.server)
        }
        #expect(problem { _ in } == nil && problem({ _ in }, kind: .function) == nil)
        #expect(problem { $0.name = " " } == "Enter the procedure’s name." && problem { $0.name = String(repeating: "x", count: 65) }?.contains("64") == true)
        #expect(problem { $0.parameters[0].name = "" } == "Enter each parameter’s name." && problem { $0.parameters[0].type = " " } == "Enter each parameter’s type.")
        #expect(problem { $0.parameters.append(MySQLRoutineParameter(position: 2, mode: "OUT", name: "A", type: "INT")) } == "Two parameters are named “A”.")
        #expect(problem { $0.parameters.append(MySQLRoutineParameter(position: 2, mode: "OUT", name: " a", type: "INT")) } == nil)
        #expect(problem { $0.parameters.append(MySQLRoutineParameter(position: 2, mode: "OUT", name: " ", type: "INT")) } == "Enter each parameter’s name.")
        #expect(problem({ $0.returns = "" }, kind: .function)?.contains("type of the value") == true)
        #expect(problem { $0.body = "\n" }?.contains("BEGIN … END") == true)
        #expect(problem { $0.body = "SELECT 1; SELECT 2" } == "MySQL takes one statement here: put several between BEGIN and END.")
        #expect(problem { $0.body = "BEGIN SELECT 1; IF a THEN SELECT 2; END IF; END;" } == nil)
        #expect(problem { $0.body = "SELECT 1 -- one; two" } == nil)
        #expect(problem { $0.body = "DELIMITER //\nBEGIN SELECT 1; END//" }?.contains("DELIMITER") == true)
        #expect(problem { $0.body = "BEGIN SELECT 1; END\nDELIMITER ;" }?.contains("DELIMITER") == true)
        #expect(problem { $0.body = "SELECT\n  delimiter,\n  'DELIMITER //' AS d\nFROM t -- DELIMITER //" } == nil)
        #expect(problem({ $0.body = "SELECT 'return'" }, kind: .function)?.contains("RETURN") == true)
        var trigger = MySQLTriggerDraft(table: Self.items, name: "t", body: "SET NEW.n = 1")
        #expect(trigger.problem(server: Self.server) == nil)
        trigger.name = ""
        #expect(trigger.problem(server: Self.server) == "Enter the trigger’s name.")
        trigger.table.name = ""
        #expect(trigger.problem(server: Self.server) == "Choose the table the trigger is on.")
    }

    // MARK: Edits

    @Test("An edit that only changes the comment, the data it reads or whose privileges it runs with alters the routine in place, and no edit at all runs nothing: catches a routine dropped for a comment")
    func alters() {
        let old = Self.definition()
        #expect(Self.dialect.editRoutine(old, to: old.draft).way == .nothing && Self.dialect.editRoutine(old, to: old.draft).statements.isEmpty)
        var draft = old.draft
        draft.comment = "it's new"
        draft.dataAccess = "MODIFIES SQL DATA"
        draft.securityType = "INVOKER"
        let edit = Self.dialect.editRoutine(old, to: draft)
        #expect(edit.way == .alter && edit.dropped == nil && edit.setup.isEmpty
            && edit.statements == ["ALTER PROCEDURE `shop`.`p` COMMENT 'it''s new' MODIFIES SQL DATA SQL SECURITY INVOKER"])
        draft.isDeterministic = true
        #expect(Self.dialect.editRoutine(old, to: draft).way == .replace)
    }

    @Test("Any other edit drops the routine and makes it again for whoever runs it, with what’s dropped, its SQL mode and collation first, its privileges after, and what changes in words: catches privileges or a SQL mode lost with the drop")
    func replaces() {
        let grant = MySQLGrant(grantee: MySQLAccountName(user: "app"), level: .procedure(database: "shop", name: "p"), privileges: ["EXECUTE"], withGrantOption: true)
        let mine = MySQLGrant(grantee: MySQLAccountName(user: "admin"), level: .procedure(database: "shop", name: "p"), privileges: ["EXECUTE", "ALTER ROUTINE"])
        let old = Self.definition(definer: "app@%", sqlMode: "ANSI_QUOTES", collation: "utf8mb4_unicode_ci", grants: [grant, mine])
        var draft = old.draft
        draft.body = "SELECT pid + 1;"
        let edit = Self.dialect.editRoutine(old, to: draft)
        #expect(edit.way == .replace && edit.setup == ["SET SESSION sql_mode = 'ANSI_QUOTES'", "SET SESSION collation_connection = 'utf8mb4_unicode_ci'"])
        #expect(edit.statements.count == 3 && edit.statements[0] == "DROP PROCEDURE `shop`.`p`"
            && edit.statements[1].hasPrefix("CREATE DEFINER = CURRENT_USER PROCEDURE `shop`.`p`(IN pid INT -- which") && edit.statements[1].hasSuffix("SELECT pid + 1")
            && edit.statements[2] == "GRANT EXECUTE ON PROCEDURE `shop`.`p` TO `app`@`%` WITH GRANT OPTION")
        #expect(edit.dropped?.contains("CREATE DEFINER=`app`@`%` PROCEDURE `p`") == true && edit.dropped?.contains("GRANT EXECUTE, ALTER ROUTINE ON PROCEDURE `shop`.`p` TO `admin`@`%`;") == true)
        #expect(edit.check?.hasPrefix("CREATE DEFINER = CURRENT_USER PROCEDURE IF NOT EXISTS `shop`.`p`") == true)
        let notes = edit.notes.joined(separator: "\n")
        #expect(notes.contains("commits each statement") && notes.contains("It was made for app@%. It’s made again for you, admin@%, and runs with your privileges")
            && notes.contains("granted again to app@%") && notes.contains("session settings"))
        // A latin1 collation is left, and said: the client writes in utf8mb4.
        let latin = Self.dialect.editRoutine(Self.definition(collation: "latin1_swedish_ci"), to: draft)
        #expect(latin.setup.isEmpty && latin.notes.contains { $0.contains("latin1_swedish_ci") && $0.contains("utf8mb4_0900_ai_ci") })
        #expect(!notes.contains("by a client whose text"))
        let unseen = Self.dialect.editRoutine(Self.definition(grants: nil), to: draft)
        #expect(unseen.notes.contains { $0.contains("mysql.procs_priv") } && unseen.statements.count == 2)
        var parameters = draft
        parameters.parameters[0].type = "BIGINT"
        #expect(Self.dialect.editRoutine(old, to: parameters).notes.contains { $0.contains("comments in its parameter list") } && !notes.contains("parameter list"))
        let older = MySQLDialect(server: MySQLServerInfo(versionString: "8.0.28", sqlMode: Self.mode, currentUser: "admin@%")).editRoutine(Self.definition(), to: draft)
        #expect(older.check == nil && older.notes.contains { $0.hasPrefix("If MySQL refuses") })
    }

    @Test("A routine made under another SQL mode is written in it, and altered in the session’s: catches a comment whose backslashes double, or a body split at a quote it doesn’t have")
    func otherModes() {
        let old = Self.definition(sqlMode: "NO_BACKSLASH_ESCAPES")
        var draft = old.draft
        draft.comment = "a\\b"
        #expect(Self.dialect.editRoutine(old, to: draft).statements == ["ALTER PROCEDURE `shop`.`p` COMMENT 'a\\\\b'"])
        draft.body = "BEGIN SELECT 'C:\\'; SELECT 2; END"
        let edit = Self.dialect.editRoutine(old, to: draft)
        #expect(edit.statements.last?.contains("COMMENT 'a\\b'\n") == true && edit.check?.contains("COMMENT 'a\\b'\n") == true)
        #expect(draft.problem(server: Self.dialect.reading(sqlMode: old.sqlMode).server) == nil)
        #expect(Self.dialect.reading(sqlMode: "ANSI_QUOTES").server?.sqlMode == "ANSI_QUOTES" && MySQLDialect(server: nil).reading(sqlMode: "ANSI_QUOTES").server == nil)
    }

    @Test("A routine’s new name makes the new one before the old one goes, its privileges with it, and a name that differs only in case replaces it: catches a rename that could lose the routine, or one MySQL refuses as already there")
    func renames() {
        let grant = MySQLGrant(grantee: MySQLAccountName(user: "app"), level: .procedure(database: "shop", name: "p"), privileges: ["EXECUTE"])
        let old = Self.definition(grants: [grant])
        var draft = old.draft
        draft.name = "q"
        let edit = Self.dialect.editRoutine(old, to: draft)
        #expect(edit.way == .rename && edit.check == nil && edit.statements.first?.contains("PROCEDURE `shop`.`q`") == true
            && edit.statements[1] == "GRANT EXECUTE ON PROCEDURE `shop`.`q` TO `app`@`%`" && edit.statements.last == "DROP PROCEDURE `shop`.`p`" && edit.dropped != nil)
        draft.name = "P"
        #expect(Self.dialect.editRoutine(old, to: draft).way == .replace)
    }

    @Test("A trigger is always dropped first, then made again in its place among the others, and put back there: catches rows that fire both, or a trigger that moves to the end")
    func triggers() {
        let draft = MySQLTriggerDraft(table: Self.items, name: "t2", order: .follows("t1"), body: "BEGIN SET NEW.n = 2; SET @x = 1; END")
        let old = MySQLTriggerDefinition(draft: draft, definer: "app@%", sqlMode: Self.mode, createStatement: Self.triggerText)
        var changed = draft
        changed.name = "t9"
        changed.body = "SET NEW.n = 3"
        let edit = Self.dialect.editTrigger(old, to: changed)
        #expect(edit.way == .replace && edit.statements == ["DROP TRIGGER `shop`.`t2`",
            "CREATE DEFINER = CURRENT_USER TRIGGER `shop`.`t9` BEFORE INSERT ON `shop`.`items` FOR EACH ROW FOLLOWS `t1`\nSET NEW.n = 3"])
        // MySQL checks the new definition under the old one’s name, where it makes nothing.
        #expect(edit.check?.hasPrefix("CREATE DEFINER = CURRENT_USER TRIGGER IF NOT EXISTS `shop`.`t2` BEFORE INSERT") == true)
        // Put back in its place, or after the others when t1 has gone; for its definer, or for whoever runs it.
        let placed = "TRIGGER `t2` BEFORE INSERT ON `items` FOR EACH ROW FOLLOWS `t1` BEGIN SET NEW.n = 2; SET @x = 1; END"
        let unplaced = placed.replacingOccurrences(of: " FOLLOWS `t1`", with: "")
        #expect(edit.restore.map(\.statement) == ["CREATE DEFINER=`app`@`%` " + placed, "CREATE DEFINER=`app`@`%` " + unplaced, "CREATE " + placed, "CREATE " + unplaced])
        #expect(edit.restore.map(\.isForYou) == [false, false, true, true] && edit.dropped?.hasPrefix("DELIMITER") == true && edit.dropped?.contains("FOLLOWS `t1`") == true)
        #expect(edit.notes.contains { $0.contains("don’t fire it") } && edit.notes.contains { $0.contains("runs with your privileges instead of app@%’s") })
        #expect(Self.dialect.editTrigger(old, to: draft).way == .nothing)
    }

    // MARK: Running

    /// A server that answers OK to everything but the first statement holding each marker, which it refuses (with the
    /// error and as many times as given).
    static func refusing(_ refusals: [(marker: String, number: Int, times: Int)]) -> ScriptedRelationalSession {
        let left = Remaining(refusals.map(\.times))
        return session { sql in
            for (index, refusal) in refusals.enumerated() where sql.contains(refusal.marker) && left.take(index) {
                return Fake.error(refusal.number, "refused: \(refusal.marker)", sqlState: "42000")
            }
            return Fake.ok
        }
    }

    /// A session to a server that answers every statement as given.
    static func session(_ respond: @escaping @Sendable (_ sql: String) throws -> [RelationalEvent]) -> ScriptedRelationalSession {
        ScriptedRelationalSession(kind: .mySQL, dialect: dialect, serverDescription: server.serverDescription, serverVersion: server.versionString, user: "admin",
                                  defaultDatabase: "shop", databases: [RelationalDatabase(name: "shop")]) { sql, _, _ in try respond(sql) }
    }

    /// How many times each refusal has left.
    final class Remaining: @unchecked Sendable {
        // Unchecked: `counts` is only touched under `lock`.
        private let lock = NSLock()
        private var counts: [Int]

        init(_ counts: [Int]) { self.counts = counts }

        func take(_ index: Int) -> Bool {
            lock.withLock {
                guard counts[index] > 0 else { return false }
                counts[index] -= 1
                return true
            }
        }
    }

    /// What running an edit throws; nil when it goes through. The scripted server answers only what it runs, so it doesn’t
    /// look again at what it edits.
    static func failure(of edit: MySQLStoredProgramEdit, session: ScriptedRelationalSession) async -> (any Error)? {
        do {
            try await unwatched(edit).run(session: session)
            return nil
        } catch {
            return error
        }
    }

    /// An edit that doesn’t look again at what it edits before it runs.
    static func unwatched(_ edit: MySQLStoredProgramEdit) -> MySQLStoredProgramEdit {
        var edit = edit
        edit.original = nil
        return edit
    }

    static func edited(_ old: MySQLRoutineDefinition, body: String = "SELECT pid + 1") -> MySQLStoredProgramEdit {
        var draft = old.draft
        draft.body = body
        return unwatched(dialect.editRoutine(old, to: draft))
    }

    @Test("An edit looks again before it drops anything, and leaves what someone changed since it was opened alone: catches a colleague’s change dropped unseen")
    func looksAgain() async throws {
        let reader = MySQLCatalogReader(server: Self.server)
        let old = try await reader.routineDefinition(Self.procedure(), session: Self.session(Self.procedureText, grants: Self.granted("Execute")))
        var draft = old.draft
        draft.body = "SELECT 2"
        let edit = Self.dialect.editRoutine(old, to: draft)
        // Granted again by someone else, as when an old one was put back, it’s still the one that was read.
        let same = Self.session(Self.procedureText, grants: Self.granted("Execute", by: "root@localhost"))
        try await edit.run(session: same)
        #expect(same.base.sentSQL.contains("DROP PROCEDURE `shop`.`p1`"))
        for changed in [Self.session(Self.procedureText.replacingOccurrences(of: "SELECT 2;", with: "SELECT 3;"), grants: Self.granted("Execute")),
                        Self.session(Self.procedureText, grants: Self.granted("Execute,Alter Routine")), Self.session(nil, grants: Self.granted("Execute"))] {
            do {
                try await edit.run(session: changed)
                Issue.record("a procedure someone changed was dropped")
            } catch let error as MySQLStoredProgramEditError {
                #expect(error.outcome == .untouched && error.applied.isEmpty && !changed.base.sentSQL.contains { $0.hasPrefix("DROP") })
            }
        }
        let trigger = MySQLTriggerDefinition(draft: MySQLTriggerDraft(table: Self.items, name: "t2", order: .follows("t1"), body: "SET @x = 1"), sqlMode: Self.mode,
                                             collation: "utf8mb4_0900_ai_ci", createStatement: Self.triggerText)
        func session(body: String) -> ScriptedRelationalSession {
            Fake.session(server: Self.server, rules: [
                .init("FROM information_schema.TRIGGERS", Fake.table([["name": "t2", "table_name": "items", "event": "INSERT", "timing": "BEFORE", "action_order": "1",
                                                                       "body": body, "definer": "app@%", "sql_mode": Self.mode]])),
                .init("SHOW CREATE TRIGGER", Fake.showCreateTrigger("t2", "CREATE DEFINER=`app`@`%` TRIGGER `t2` BEFORE INSERT ON `items` FOR EACH ROW \(body)")),
            ])
        }
        let original = MySQLStoredProgramEdit.Original.trigger(trigger)
        #expect(try await original.isCurrent(session: session(body: "SET @x = 1")))
        #expect(try await !original.isCurrent(session: session(body: "SET @x = 2")))
    }

    @Test("An edit runs in order on a connection of its own, in the routine’s database, the settings and MySQL’s check first: catches a SQL mode set on a pooled connection")
    func runs() async throws {
        let session = Self.refusing([])
        let edit = Self.edited(Self.definition(sqlMode: "ANSI_QUOTES"))
        try await edit.run(session: session)
        #expect(session.sentSQL == edit.setup + [edit.check].compactMap { $0 } + edit.statements)
        #expect(session.calls.allSatisfy { $0.isDedicated && $0.database == "shop" } && session.openedConnections.allSatisfy(\.isClosed))
        let nothing = Self.refusing([])
        try await Self.dialect.editRoutine(Self.definition(), to: Self.definition().draft).run(session: nothing)
        #expect(nothing.sentSQL.isEmpty)
    }

    @Test("A definition MySQL’s check refuses drops nothing: catches a typo that costs a procedure")
    func checkRefuses() async {
        let session = Self.refusing([("IF NOT EXISTS", 1064, 1)])
        do {
            try await Self.edited(Self.definition()).run(session: session)
            Issue.record("the refused check went through")
        } catch let error as MySQLStoredProgramEditError {
            #expect(error.outcome == .untouched && !session.sentSQL.contains { $0.hasPrefix("DROP") })
            #expect(error.errorDescription?.hasPrefix("Nothing was dropped or changed.\nrefused") == true, "\(error.errorDescription ?? "")")
        } catch {
            Issue.record("\(error)")
        }
    }

    @Test("A drop MySQL refuses leaves everything as it was, and a definition it refuses once the old one is dropped puts the old one back: catches a lost procedure")
    func putsBack() async {
        func outcome(_ session: ScriptedRelationalSession, _ edit: MySQLStoredProgramEdit = Self.edited(Self.definition(definer: "app@%"))) async -> MySQLStoredProgramEditError? {
            await Self.failure(of: edit, session: session) as? MySQLStoredProgramEditError
        }
        let kept = Self.refusing([("DROP PROCEDURE", 1227, 1)])
        #expect(await outcome(kept)?.outcome == .untouched && !kept.sentSQL.contains { $0.hasPrefix("CREATE DEFINER = CURRENT_USER PROCEDURE `") })
        let back = Self.refusing([("CREATE DEFINER = CURRENT_USER PROCEDURE `", 1418, 1)])
        let backError = await outcome(back)
        #expect(backError?.outcome == .putBack(madeForYou: false) && back.sentSQL.last?.hasPrefix("CREATE DEFINER=`app`@`%` PROCEDURE `p`") == true)
        #expect(backError?.applied.isEmpty == true && backError?.errorDescription?.contains("put the old one back.\nrefused") == true)
        let mine = Self.refusing([("CREATE DEFINER = CURRENT_USER PROCEDURE `", 1418, 1), ("CREATE DEFINER=`app`@`%`", 1227, 1)])
        let mineError = await outcome(mine)
        #expect(mineError?.outcome == .putBack(madeForYou: true) && mine.sentSQL.last?.hasPrefix("CREATE PROCEDURE `p`") == true
            && mineError?.errorDescription?.contains("made for you instead of app@%") == true)
        let lost = Self.refusing([("CREATE DEFINER = CURRENT_USER PROCEDURE `", 1419, 1), ("CREATE DEFINER=`app`@`%`", 1227, 1), ("CREATE PROCEDURE `p`", 1419, 1)])
        let lostError = await outcome(lost)
        if case .lost(let problem)? = lostError?.outcome { #expect(problem.contains("app")) } else { Issue.record("\(String(describing: lostError))") }
        #expect(lostError?.errorDescription?.contains("is gone") == true && lostError?.applied == ["DROP PROCEDURE `shop`.`p`"])
        let there = Self.refusing([("CREATE DEFINER = CURRENT_USER PROCEDURE `", 1419, 1), ("CREATE DEFINER=`app`@`%`", 1304, 1)])
        #expect(await outcome(there)?.outcome == .unclear)
        let grant = MySQLGrant(grantee: MySQLAccountName(user: "app"), level: .procedure(database: "shop", name: "p"), privileges: ["EXECUTE"])
        let ungranted = Self.refusing([("GRANT", 1410, 1)])
        let grantError = await outcome(ungranted, Self.edited(Self.definition(grants: [grant])))
        #expect(grantError?.outcome == .partly && grantError?.applied.count == 2 && grantError?.errorDescription?.contains("was made again") == true)
        // The privileges the drop took away come back with the old one.
        let granted = Self.refusing([("CREATE DEFINER = CURRENT_USER PROCEDURE `", 1418, 1)])
        #expect(await outcome(granted, Self.edited(Self.definition(grants: [grant])))?.outcome == .putBack(madeForYou: false))
        #expect(granted.sentSQL.last == "GRANT EXECUTE ON PROCEDURE `shop`.`p` TO `app`@`%`", "\(granted.sentSQL)")
        let bare = Self.refusing([("CREATE DEFINER = CURRENT_USER PROCEDURE `", 1418, 1), ("GRANT", 1410, 1)])
        let bareError = await outcome(bare, Self.edited(Self.definition(grants: [grant])))
        if case .putBack(false, let problem?)? = bareError?.outcome { #expect(problem.contains("refused: GRANT")) } else { Issue.record("\(String(describing: bareError))") }
        #expect(bareError?.errorDescription?.contains("couldn’t be granted again") == true)
        var renamed = Self.definition().draft
        renamed.name = "q"
        let rename = Self.dialect.editRoutine(Self.definition(), to: renamed)
        let undropped = Self.refusing([("DROP PROCEDURE", 1227, 1)])
        let renameError = await outcome(undropped, rename)
        #expect(renameError?.outcome == .partly && renameError?.errorDescription?.contains("under its new name, but the old one is still there.") == true)
        let unmade = Self.refusing([("CREATE DEFINER", 1064, 1)])
        #expect(await outcome(unmade, rename)?.outcome == .untouched && !unmade.sentSQL.contains { $0.hasPrefix("DROP") })
    }

    @Test("A connection lost while the new one is made puts the old one back on another: catches a routine lost with its connection")
    func putsBackAfterALostConnection() async {
        let left = Remaining([1])
        let session = Self.session { sql in
            if sql.hasPrefix("CREATE DEFINER = CURRENT_USER PROCEDURE `"), left.take(0) { throw DatabaseError.connection(message: "The server closed the connection.") }
            return Fake.ok
        }
        do {
            try await Self.edited(Self.definition(sqlMode: "ANSI_QUOTES")).run(session: session)
            Issue.record("the lost connection went unnoticed")
        } catch let error as MySQLStoredProgramEditError {
            #expect(error.outcome == .putBack(madeForYou: false) && session.openedConnections.count == 2)
            #expect(session.sentSQL.suffix(2).first == "SET SESSION sql_mode = 'ANSI_QUOTES'")
        } catch {
            Issue.record("\(error)")
        }
    }

    @Test("An answer that doesn’t come is never taken for one: a drop that may have gone through is looked at and put right, and what isn’t known is said: catches “nothing was dropped” over a lost procedure")
    func answersThatDoNotCome() async {
        let lost = DatabaseError.connection(message: "The server closed the connection.")
        func session(_ marker: String, throwing error: any Error, then refusals: [(marker: String, number: Int)] = []) -> ScriptedRelationalSession {
            let left = Remaining([1])
            return Self.session { sql in
                if sql.hasPrefix(marker), left.take(0) { throw error }
                for refusal in refusals where sql.hasPrefix(refusal.marker) { return Fake.error(refusal.number, "refused: \(refusal.marker)") }
                return Fake.ok
            }
        }
        let edit = Self.edited(Self.definition(definer: "app@%"))
        let (drop, restore) = ("DROP PROCEDURE", "CREATE DEFINER=`app`@`%`")
        for error in [lost, MySQLServerError(code: 3024, sqlState: "HY000", message: "stopped", isTimeout: true)] as [any Error] {
            let gone = session(drop, throwing: error)
            let goneError = await Self.failure(of: edit, session: gone) as? MySQLStoredProgramEditError
            #expect(goneError?.outcome == .putBack(madeForYou: false) && gone.openedConnections.count == 2 && gone.sentSQL.last?.hasPrefix(restore) == true)
            let there = session(drop, throwing: error, then: [(restore, 1304)])
            let thereError = await Self.failure(of: edit, session: there) as? MySQLStoredProgramEditError
            #expect(thereError?.outcome == .untouched && thereError?.errorDescription?.hasPrefix("Nothing was dropped or changed.") == true)
        }
        let stopped = session(drop, throwing: CancellationError(), then: [(restore, 1304)])
        #expect(await Self.failure(of: edit, session: stopped) is CancellationError)
        let unknown = session(drop, throwing: lost, then: [(restore, 1227), ("CREATE PROCEDURE `p`", 1419)])
        let unknownError = await Self.failure(of: edit, session: unknown) as? MySQLStoredProgramEditError
        #expect(unknownError?.applied.isEmpty == true && unknownError?.errorDescription?.contains("may be gone") == true)
        // The new one was made, though the answer didn’t come: its privileges are granted all the same.
        let grant = MySQLGrant(grantee: MySQLAccountName(user: "app"), level: .procedure(database: "shop", name: "p"), privileges: ["EXECUTE"])
        let made = session("CREATE DEFINER = CURRENT_USER PROCEDURE `", throwing: lost, then: [(restore, 1304)])
        let madeError = await Self.failure(of: Self.edited(Self.definition(definer: "app@%", grants: [grant])), session: made) as? MySQLStoredProgramEditError
        #expect(madeError?.outcome == .unclear && made.sentSQL.last?.hasPrefix("GRANT EXECUTE") == true && madeError?.errorDescription?.contains("the old one or the new one") == true)
        var commented = Self.definition().draft
        commented.comment = "new"
        let altered = await Self.failure(of: Self.dialect.editRoutine(Self.definition(), to: commented), session: session("ALTER", throwing: lost)) as? MySQLStoredProgramEditError
        #expect(altered?.outcome == .unclear && altered?.errorDescription?.contains("may or may not be changed") == true)
        var renamed = Self.definition().draft
        renamed.name = "q"
        let renaming = await Self.failure(of: Self.dialect.editRoutine(Self.definition(), to: renamed), session: session("CREATE DEFINER", throwing: lost)) as? MySQLStoredProgramEditError
        #expect(renaming?.outcome == .unclear && renaming?.errorDescription?.contains("The old procedure is still there") == true)
    }

    @Test("A stop before the drop changes nothing, and one after it doesn’t keep the new one from being made: catches a procedure lost to Stop")
    func stops() async {
        final class Running: @unchecked Sendable {
            // Unchecked: `task` is only touched under `lock`.
            private let lock = NSLock()
            private var task: Task<Void, any Error>?

            func start(_ edit: MySQLStoredProgramEdit, on session: ScriptedRelationalSession) -> Task<Void, any Error> {
                lock.withLock {
                    let started = Task { try await edit.run(session: session) }
                    task = started
                    return started
                }
            }

            func stop() { lock.withLock { task?.cancel() } }
        }
        let edit = Self.edited(Self.definition())
        let early = Running()
        let before = Self.session { sql in
            guard sql.contains("IF NOT EXISTS") else { return Fake.ok }
            early.stop()
            throw CancellationError()
        }
        await #expect(throws: CancellationError.self) { try await early.start(edit, on: before).value }
        #expect(!before.sentSQL.contains { $0.hasPrefix("DROP") })
        let late = Running()
        let after = Self.session { sql in
            if sql.hasPrefix("DROP") { late.stop() }
            return Fake.ok
        }
        _ = try? await late.start(edit, on: after).value
        let dropped = after.sentSQL.firstIndex { $0.hasPrefix("DROP") } ?? after.sentSQL.count
        #expect(after.sentSQL.dropFirst(dropped + 1).contains { $0.hasPrefix("CREATE DEFINER") }, "\(after.sentSQL)")
    }

    // MARK: The binary log’s rules

    @Test("With the binary log on, functions and triggers need SUPER, and functions must say how they use data; procedures don’t, and neither does a server that trusts creators: catches a function dropped that can’t be made again")
    func rules() async throws {
        func rules(logBin: String, trusts: String = "0", grants: [String]) async throws -> MySQLStoredProgramRules {
            try await MySQLStoredProgramRules.read(session: Fake.session(server: Self.server, rules: [
                .init("@@log_bin", Fake.rows(["log_bin", "trusts_creators"], [[logBin, trusts]])),
                .init("SHOW GRANTS", Fake.rows(["Grants for admin@%"], grants.map { [$0] })),
            ]))
        }
        let ordinary = try await rules(logBin: "1", grants: ["GRANT USAGE ON *.* TO `app`@`%`", "GRANT ALL PRIVILEGES ON `shop`.* TO `app`@`%`"])
        #expect(ordinary.creatorRefusal(of: .function)?.contains("SUPER") == true && ordinary.creatorRefusal(of: nil)?.contains("SUPER") == true)
        #expect(ordinary.creatorRefusal(of: .procedure) == nil)
        let admin = try await rules(logBin: "1", grants: ["GRANT SELECT, SUPER, EXECUTE ON *.* TO `admin`@`%` WITH GRANT OPTION"])
        #expect(admin.creatorRefusal(of: .function) == nil && admin.restrictsCreators)
        var draft = MySQLRoutineDraft(database: "shop", name: "f", kind: .function, body: "RETURN 1")
        #expect(admin.characteristicsRefusal(of: draft)?.contains("DETERMINISTIC, NO SQL or READS SQL DATA") == true)
        draft.dataAccess = "READS SQL DATA"
        #expect(admin.characteristicsRefusal(of: draft) == nil)
        draft.dataAccess = "MODIFIES SQL DATA"
        draft.isDeterministic = true
        #expect(admin.characteristicsRefusal(of: draft) == nil)
        for open in [try await rules(logBin: "0", grants: []), try await rules(logBin: "1", trusts: "1", grants: [])] {
            #expect(open.creatorRefusal(of: .function) == nil && open.characteristicsRefusal(of: MySQLRoutineDraft(database: "", name: "f", kind: .function, body: "")) == nil)
        }
    }
}
