import Foundation
import Testing
@testable import PuggleDBKit

/// Objects named with quotes, backticks, backslashes, combining marks, line breaks and emoji, on every live server the run
/// started: made, read, changed, scripted, made again from the script and dropped, beside a table nothing else may touch.
/// Scratch databases only (the ones with such names are `puggledb_t_names_…` too), all dropped in every case. Also what a
/// generated script keeps between sessions with other settings.
@Suite("Live: MySQL names", .enabled(if: MySQLLive.isAvailable), .inTurns, .timeLimit(.minutes(5)))
struct LiveMySQLNameTests {
    static let servers = MySQLLive.Server.allCases

    /// Marks that join the character before them, and characters that join the one after them.
    static let marks = ["\u{301}", "\u{FE0F}", "\u{20E3}", "\u{200C}", "\u{600}", "\u{D4E}"]

    /// Names MySQL takes whole.
    static let names: [String] = [
        "it's", "say \"hi\"", "a`b", "`", "``", "'", "\"", "a\\b", "\\", "\\'", "x\ny", "x\r\ny", "x\ry", "tab\there", "x\nDROP TABLE sentinel;#", "x\r-- y",
        "x` WHERE 1=0 UNION SELECT 1#", "x'; DROP TABLE sentinel; -- .", "x\"; DROP TABLE sentinel; -- .", "*/ DROP TABLE sentinel /*", "/*!99999 x */", "DELIMITER //",
        "a.b", "`a`.`b`", "\u{1FEF}x", "\u{37E}y", "☃\u{FE0F}", "1\u{FE0F}\u{20E3}", "é", "e\u{301}", " FOR EACH ROW SET x", " lead", "nbsp\u{A0}", "AS `x`",
        "x) ENGINE=InnoDB; --", "%_!", "a/b", "$$", "@@x", "x DEFAULT 'y", "x COMMENT \"y\"",
    ] + marks.flatMap { mark in ["x`\(mark) WHERE 1=0 UNION SELECT 1#", "x'\(mark); DROP TABLE sentinel; --", "x\"\(mark)y", "x\\\(mark)", "\(mark)`x", "\(mark)'x"] }

    /// Whether two texts are the same scalars (`==` takes canonically equal ones for the same).
    static func same(_ one: String?, _ other: String) -> Bool { one.map { Array($0.unicodeScalars) } == Array(other.unicodeScalars) }

    /// Runs `body` for one name, recording what it throws, so one run shows every name that fails.
    static func checking(_ name: String, _ stage: String, _ body: () async throws -> Void) async {
        do {
            try await body()
        } catch {
            Issue.record("\(stage), \(name.debugDescription): \(error.localizedDescription)")
        }
    }

    /// The rows of each query, one after another.
    static func rows(_ queries: [String], in database: String, session: any MySQLSession) async throws -> [[String?]] {
        var rows: [[String?]] = []
        for query in queries { rows += try await session.query(query, in: database).rows }
        return rows
    }

    /// Runs statements one after another; the one that fails is named.
    static func run(_ statements: [String], in database: String, session: any MySQLSession) async throws {
        for statement in statements {
            do {
                _ = try await session.execute(statement, in: database)
            } catch {
                throw MySQLCatalogError("\(error.localizedDescription) (\(statement.prefix(600)))")
            }
        }
    }

    /// What was made of one name: a table with a column, an index and a check of that name and a row that holds it, a view, a
    /// procedure and a trigger.
    struct Made {
        var database: String
        var name: String
        var table: RelationalObjectRef { RelationalObjectRef(database: database, schema: "", name: name) }
        var view: RelationalObjectRef { RelationalObjectRef(database: database, schema: "", name: name + " v") }
        var procedure: RelationalRoutine { RelationalRoutine(database: database, schema: "", name: name, routineID: "PROCEDURE", kind: .procedure) }
        var targets: [RelationalDefinitionTarget] { [.object(table, .table), .object(view, .view), .routine(procedure), .trigger(table, name)] }
    }

    /// MySQL refuses a routine whose body names something in backticks with a backtick and a character past ASCII in it (it
    /// misreads the name in its own copy of the body), whoever sends it.
    static func canBeInBody(_ name: String) -> Bool {
        !MySQLQuoting.contains("`", in: name) || name.unicodeScalars.allSatisfy(\.isASCII)
    }

    static func make(_ made: Made, session: any MySQLSession) async throws {
        let name = made.name
        let dialect = MySQLDialect(server: session.server)
        let quoted = MySQLQuoting.name(name)
        let table = MySQLTableDraft(table: made.table, columns: [
            RelationalColumnDraft(name: "id", type: "int", isNullable: false),
            RelationalColumnDraft(name: name, type: "varchar(200)", defaultExpression: MySQLQuoting.string(name), comment: name),
        ], primaryKey: ["id"], indexes: [RelationalIndexDraft(name: name, keys: [RelationalIndexKey(column: name)])],
            constraints: [RelationalConstraintDraft(name: name, kind: .check, expression: "id > 0")])
        let value = canBeInBody(name) ? "\(quoted) AS \(quoted)" : MySQLQuoting.string(name)
        let procedure = MySQLRoutineDraft(database: made.database, name: name, parameters: [MySQLRoutineParameter(position: 1, mode: "IN", name: name, type: "varchar(200)")],
                                          comment: name, body: "BEGIN SELECT \(value); SELECT 2; END")
        let trigger = MySQLTriggerDraft(table: made.table, name: name, timing: "AFTER", event: "DELETE", body: "SET @t = " + MySQLQuoting.string(name))
        try await run(dialect.createTable(table) + ["INSERT INTO \(MySQLQuoting.name(name, in: made.database)) (id) VALUES (1)"]
            + dialect.createView(MySQLViewDraft(view: made.view, columns: [name], query: "SELECT \(quoted) FROM \(quoted)"))
            + dialect.createRoutine(procedure) + dialect.createTrigger(trigger), in: made.database, session: session)
    }

    @Test("Names with quotes, backticks, backslashes, marks and line breaks are read, changed, scripted, made again and dropped as themselves: catches a name whose quote runs the rest of it", arguments: servers)
    func names(_ server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLLive.withScratchDatabase("names", on: server) { session, database in
            let dialect = MySQLDialect(server: session.server)
            let reader = MySQLCatalogReader(server: session.server)
            try await Self.run(["CREATE TABLE sentinel (id INT PRIMARY KEY)", "INSERT INTO sentinel VALUES (1)"], in: database, session: session)
            let all = Self.names.map { Made(database: database, name: $0) }
            for made in all { await Self.checking(made.name, "Making") { try await Self.make(made, session: session) } }
            // Read.
            let listed = try await reader.objects(in: "", database: database, session: session).map(\.ref.name)
            let routines = try await reader.routines(in: "", database: database, session: session).map(\.name)
            for made in all {
                let name = made.name
                await Self.checking(name, "Reading") {
                    #expect(listed.contains { Self.same($0, name) } && listed.contains { Self.same($0, made.view.name) } && routines.contains { Self.same($0, name) }, "\(name.debugDescription)")
                    let details = try await reader.mysqlDetails(of: made.table, session: session)
                    let column = try #require(details.details.columns.last)
                    #expect(Self.same(column.name, name) && Self.same(column.comment, name), "\(name.debugDescription): \(column.name.debugDescription)")
                    #expect(details.details.indexes.contains { Self.same($0.name, name) }, "\(name.debugDescription)")
                    #expect(details.details.constraints.contains { $0.kind == .check && Self.same($0.name, name) }, "\(name.debugDescription)")
                    #expect(details.triggers.contains { Self.same($0.name, name) }, "\(name.debugDescription)")
                    let top = try await MySQLScripting.selectTopSQL(made.table, rows: 5, session: session)
                    let rows = try await session.query(top.trimmingCharacters(in: CharacterSet(charactersIn: ";\n ")), in: database).rows
                    #expect(rows.count == 1 && Self.same(rows.first?.last ?? nil, name), "\(name.debugDescription): \(top)")
                    let info = try await reader.routineInfo(made.procedure, session: session)
                    #expect(Self.same(info.parameters.first?.name, name) && Self.same(info.routine.comment, name), "\(name.debugDescription)")
                    let call = try #require(MySQLScripting.callStatements(info, values: [name: name], server: session.server).first)
                    let called = try await session.execute(call, in: database)
                    #expect(Self.same(called.first?.rows.first?.first ?? nil, name), "\(call)")
                }
                await Self.checking(name, "Changing") {
                    // A comment, which writes the column’s whole definition, then a name.
                    for edit in [RelationalTableEdit.setComment(column: name, text: name + name), .renameColumn(name: name, to: name + "2"), .setComment(column: nil, text: name)] {
                        try await Self.run(MySQLScripting.changePlan([edit], for: made.table, session: session).statements, in: database, session: session)
                    }
                    let changed = try await reader.mysqlDetails(of: made.table, session: session)
                    let column = try #require(changed.details.columns.last)
                    #expect(Self.same(column.name, name + "2") && Self.same(column.comment, name + name) && Self.same(changed.options.comment, name), "\(name.debugDescription)")
                    #expect(column.type.name == "varchar(200)" && changed.details.columns.count == 2)
                    // The view’s column was renamed under it.
                    try await Self.run(dialect.createView(MySQLViewDraft(view: made.view, columns: [name], query: "SELECT \(MySQLQuoting.name(name + "2")) FROM \(MySQLQuoting.name(name))",
                                                                         replaces: true)), in: database, session: session)
                }
            }
            // Scripted, and made again.
            let targets = all.flatMap(\.targets)
            let script = try await dialect.scriptObjects(targets, options: RelationalScriptOptions(data: .schemaAndData), session: session) { _ in }
            #expect(!script.contains("wasn’t scripted"))
            try await MySQLLive.withScratchDatabase("names_copy", on: server) { copy, copyDatabase in
                let connection = try await copy.openConnection(to: copyDatabase)
                for statement in try MySQLScript(script).statements {
                    await Self.checking(String(statement.text.prefix(300)), "Running the script") { _ = try await connection.execute(statement.text) }
                }
                await connection.close()
                for made in all {
                    await Self.checking(made.name, "Making again") {
                        for target in made.targets {
                            let source = try await reader.definition(of: target, session: session)
                            let remade = try await reader.definition(of: LiveMySQLCatalogTests.retarget(target, to: copyDatabase), session: copy)
                            #expect(Self.same(remade, source), "\(source)\n\(remade)")
                        }
                        let table = MySQLQuoting.name(made.name)
                        let before = try await session.query("SELECT * FROM \(table)", in: database).rows
                        let after = try await copy.query("SELECT * FROM \(table)", in: copyDatabase).rows
                        #expect(before == after && before.count == 1 && Self.same(after.first?.last ?? nil, made.name), "\(made.name.debugDescription)")
                        // Its own DROP and CREATE runs.
                        for target in made.targets.dropFirst() {
                            let again = try await dialect.script(.dropAndCreate, for: LiveMySQLCatalogTests.retarget(target, to: copyDatabase), options: RelationalScriptOptions(), session: copy)
                            try await Self.run(MySQLScript(again).statements.map(\.text), in: copyDatabase, session: copy)
                        }
                    }
                }
            }
            // Dropped, each part alone.
            for made in all {
                await Self.checking(made.name, "Dropping") {
                    try await Self.run(dialect.drop(.trigger(made.table, made.name), cascade: false) + dialect.drop(.routine(made.procedure), cascade: false)
                        + dialect.drop(.object(made.view, .view), cascade: false) + dialect.drop(.constraint(made.table, made.name), cascade: false)
                        + dialect.drop(.index(made.table, made.name), cascade: false) + dialect.dropColumn(made.name + "2", from: made.table, cascade: false)
                        + dialect.truncate([made.table], options: []) + dialect.drop(.object(made.table, .table), cascade: false), in: database, session: session)
                }
            }
            #expect(try await reader.objects(in: "", database: database, session: session).map(\.ref.name) == ["sentinel"])
            #expect(try await reader.routines(in: "", database: database, session: session).isEmpty)
            #expect(try await session.query("SELECT COUNT(*) FROM sentinel", in: database).rows == [["1"]])
            // MySQL would make `?` of an emoji in a name: the sentence comes back instead, and nothing is made or dropped.
            try await Self.run(["CREATE TABLE `?` (a INT)"], in: database, session: session)
            let face = RelationalObjectRef(database: database, schema: "", name: "🙂")
            for statements in [dialect.createTable(face, columns: [RelationalColumnDraft(name: "a", type: "int")], comment: ""),
                               dialect.rename(RelationalObjectRef(database: database, schema: "", name: "sentinel"), kind: .table, to: "🙂")] {
                await #expect(throws: MySQLCatalogError.self) { try await Self.run(statements, in: database, session: session) }
            }
            #expect(Set(try await reader.objects(in: "", database: database, session: session).map(\.ref.name)) == ["sentinel", "?"])
        }
    }

    @Test("MySQL turns a comment’s emoji into question marks (tables, columns, indexes, procedures and events alike), so PuggleDB’s statements refuse such a comment before anything changes, and keep one with characters up to U+FFFF: catches a comment saved as “a ? face”",
          arguments: servers)
    func emojiComments(_ server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLLive.withScratchDatabase("comments", on: server) { session, database in
            let dialect = MySQLDialect(server: session.server)
            try await Self.run(["CREATE TABLE notes (id INT PRIMARY KEY, body TEXT)", "CREATE PROCEDURE p() SELECT 1",
                                "CREATE EVENT e ON SCHEDULE AT '2035-01-01 00:00:00' DISABLE DO DO 1"], in: database, session: session)
            let comments = "SELECT (SELECT TABLE_COMMENT FROM information_schema.TABLES WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'notes'), "
                + "(SELECT COLUMN_COMMENT FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'notes' AND COLUMN_NAME = 'body'), "
                + "(SELECT ROUTINE_COMMENT FROM information_schema.ROUTINES WHERE ROUTINE_SCHEMA = DATABASE() AND ROUTINE_NAME = 'p'), "
                + "(SELECT EVENT_COMMENT FROM information_schema.EVENTS WHERE EVENT_SCHEMA = DATABASE() AND EVENT_NAME = 'e'), "
                + "(SELECT MAX(INDEX_COMMENT) FROM information_schema.STATISTICS WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'notes' AND INDEX_NAME = 'said')"
            func read() async throws -> [String] { try await session.query(comments, in: database).rows.first?.map { $0 ?? "NULL" } ?? [] }
            // Sent anyway, they’re kept with a question mark for the emoji, with only a warning.
            try await Self.run(["ALTER TABLE notes COMMENT = 'a 🙂 face'", "ALTER TABLE notes MODIFY body TEXT COMMENT 'a 🙂 face'", "ALTER PROCEDURE p COMMENT 'a 🙂 face'",
                                "ALTER EVENT e COMMENT 'a 🙂 face'", "CREATE INDEX said ON notes (id) COMMENT 'a 🙂 face'"], in: database, session: session)
            #expect(try await read() == Array(repeating: "a ? face", count: 5))
            // PuggleDB’s statements say so instead, and nothing changes.
            let table = RelationalObjectRef(database: database, schema: "", name: "notes")
            let procedure = RelationalRoutine(database: database, schema: "", name: "p", routineID: "PROCEDURE", kind: .procedure)
            let event = RelationalDefinitionTarget.other(kind: "event", database: database, schema: nil, name: "e", parent: nil)
            let column = try await MySQLScripting.changePlan([.setComment(column: "body", text: "b 😺")], for: table, session: session).statements
            let index = dialect.createIndex(RelationalIndexDraft(name: "told", keys: [RelationalIndexKey(column: "id")], comment: "b 😺"), on: table)
            for statements in [dialect.setComment("b 😺", on: .object(table, .table)), dialect.setComment("b 😺", on: .routine(procedure)), dialect.setComment("b 😺", on: event),
                               column, index] {
                let error = await #expect(throws: MySQLCatalogError.self) { try await Self.run(statements, in: database, session: session) }
                #expect(error?.localizedDescription.hasPrefix("MySQL’s comments can’t hold emoji (characters past U+FFFF)") == true, "\(error?.localizedDescription ?? "")")
            }
            #expect(try await read() == Array(repeating: "a ? face", count: 5))
            // Characters up to U+FFFF are kept.
            let snow = "☃\u{FE0F} snow"
            try await Self.run(dialect.setComment(snow, on: .object(table, .table)) + dialect.setComment(snow, on: .routine(procedure)) + dialect.setComment(snow, on: event)
                               + MySQLScripting.changePlan([.setComment(column: "body", text: snow)], for: table, session: session).statements, in: database, session: session)
            #expect(try await read().prefix(4) == ArraySlice(Array(repeating: snow, count: 4)))
        }
    }

    @Test("A default with emoji, which information_schema gives as “?”, is kept whole by changes PuggleDB plans from the table (comments, a rename); an expression, check, index part or ENUM label MySQL gives back without its emoji is marked and refused before anything changes: catches a default saved back as “a ? face”",
          arguments: servers)
    func emojiDefaults(_ server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLLive.withScratchDatabase("emoji", on: server) { session, database in
            try await Self.run(["CREATE TABLE t (id INT PRIMARY KEY, a VARCHAR(40) DEFAULT 'a 🙂 face', q VARCHAR(40) DEFAULT 'it''s \\\\ 🙂\\n', "
                                + "w VARCHAR(10) DEFAULT 'why?', e ENUM('x','🙂') DEFAULT 'x', d VARCHAR(40) DEFAULT (concat('🙂', 'x')), "
                                + "g VARCHAR(80) GENERATED ALWAYS AS (concat(a, '🙂')) VIRTUAL, INDEX fx ((concat(a, '🙂'))), CONSTRAINT ck CHECK (a <> '🙂'))"],
                               in: database, session: session)
            let table = RelationalObjectRef(database: database, schema: "", name: "t")
            let reader = MySQLCatalogReader(server: session.server)
            let details = try await reader.mysqlDetails(of: table, session: session).details
            func column(_ name: String) -> RelationalColumnInfo? { details.columns.first { $0.name == name } }
            #expect(column("a")?.defaultExpression == "'a 🙂 face'" && column("w")?.defaultExpression == "'why?'")
            #expect(MySQLCatalogText.hasLostCharacters(column("d")?.defaultExpression) && MySQLCatalogText.hasLostCharacters(column("g")?.computedExpression))
            #expect(MySQLCatalogText.hasLostCharacters(details.constraints.first { $0.name == "ck" }?.definition))
            let fx = try #require(details.indexes.first { $0.name == "fx" })
            #expect(fx.keys.contains { MySQLCatalogText.hasLostCharacters($0.column) })

            // Comments and a rename planned from the table keep the defaults whole (`a` is used by the check, the generated
            // column and the index, so MySQL wouldn’t rename it).
            let plan = try await MySQLScripting.changePlan([.setComment(column: "a", text: "one"), .setComment(column: "q", text: "two"),
                                                            .renameColumn(name: "q", to: "q2"), .setComment(column: "w", text: "three")],
                                                           for: table, session: session)
            try await Self.run(plan.statements, in: database, session: session)
            let defaults = "SELECT HEX(a), HEX(q2), w FROM t WHERE id = 1"
            try await Self.run(["INSERT INTO t (id) VALUES (1)"], in: database, session: session)
            #expect(try await session.query(defaults, in: database).rows == [["6120F09F99822066616365", "69742773205C20F09F99820A", "why?"]])

            // What MySQL doesn’t give back whole is refused, and nothing changes.
            func create() async throws -> String? { try await session.query("SHOW CREATE TABLE t", in: database).rows.first?[1] ?? nil }
            let before = try await create()
            let changed = try await reader.mysqlDetails(of: table, session: session).details
            let refused = [[RelationalTableEdit.setComment(column: "d", text: "four")], [.setComment(column: "g", text: "five")], [.setComment(column: "e", text: "six")],
                           [.dropConstraint(name: "ck"), .addConstraint(RelationalConstraintDraft(name: "ck", kind: .check,
                                                                                                  expression: changed.constraints.first { $0.name == "ck" }?.definition))],
                           [.dropIndex(name: "fx"), .addIndex(RelationalIndexDraft(name: "fx", keys: changed.indexes.first { $0.name == "fx" }?.keys ?? []))]]
            for edits in refused {
                let statements = MySQLAlterPlanner.plan(edits, for: changed, server: session.server).statements
                let error = await #expect(throws: MySQLCatalogError.self) { try await Self.run(statements, in: database, session: session) }
                #expect(error?.localizedDescription.hasPrefix("MySQL ") == true && error?.localizedDescription.contains("emoji") == true,
                        "\(error?.localizedDescription ?? "")")
            }
            #expect(try await create() == before)
            // A copy made from what was read (Duplicate Table…) is refused too, and isn’t made.
            let copy = RelationalObjectRef(database: database, schema: "", name: "t_copy")
            let copied = MySQLDialect(server: session.server).createTable(copy, columns: changed.columns.map(MySQLDDLStatements.draft(of:)), comment: "")
            await #expect(throws: MySQLCatalogError.self) { try await Self.run(copied, in: database, session: session) }
            #expect(try await session.query("SHOW TABLES", in: database).rows.count == 1)
        }
    }

    @Test("Databases with such names are made, opened, scripted and dropped as themselves: catches a database whose name runs the rest of it", arguments: servers)
    func databases(_ server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        let session = try await MySQLLive.session(for: server)
        let dialect = MySQLDialect(server: session.server)
        let reader = MySQLCatalogReader(server: session.server)
        let prefix = MySQLLive.scratchName("names") + "_"
        for name in ["it's", "a`b", "a\\b", "x\ny", "x`\u{301} y", "x'\u{301}", "\u{600}`x", "☃\u{FE0F}", "x\n-- `;#", "a.b", "a\"b"].map({ prefix + $0 }) {
            await Self.checking(name, "Database") {
                try await Self.run(dialect.createDatabase(name, options: [:]), in: "", session: session)
                #expect(try await session.databases().contains { Self.same($0.name, name) }, "\(name.debugDescription)")
                let connection = try await session.openConnection(to: name)
                #expect(Self.same(try await connection.query("SELECT DATABASE()").rows.first?.first ?? nil, name), "\(name.debugDescription)")
                await connection.close()
                let table = RelationalObjectRef(database: name, schema: "", name: "t")
                try await Self.run(dialect.createTable(table, columns: [RelationalColumnDraft(name: "a", type: "int")], comment: ""), in: "", session: session)
                #expect(try await reader.objects(in: "", database: name, session: session).map(\.ref.name) == ["t"])
                let target = RelationalDefinitionTarget.other(kind: "database", database: name, schema: nil, name: name, parent: nil)
                let script = try await dialect.scriptObjects([target, .object(table, .table)], options: RelationalScriptOptions(includeUse: true), session: session) { _ in }
                let statements = try MySQLScript(script).statements.map(\.text)
                let made = statements.filter { !$0.hasPrefix("SET ") }
                #expect(made.count == 3 && Self.same(made[1], "USE " + MySQLQuoting.name(name)), "\(script)")
                try await Self.run(dialect.drop(.database(name), cascade: false), in: "", session: session)
                #expect(try await !session.databases().contains { Self.same($0.name, name) })
                // Made again from its script.
                let again = try await session.openConnection(to: "")
                for statement in statements { _ = try await again.execute(statement) }
                await again.close()
                #expect(try await reader.objects(in: "", database: name, session: session).map(\.ref.name) == ["t"])
                try await Self.run(dialect.drop(.database(name), cascade: false), in: "", session: session)
                #expect(try await !session.databases().contains { Self.same($0.name, name) })
            }
            _ = try? await session.execute("DROP DATABASE IF EXISTS " + MySQLQuoting.name(name), in: "")
        }
        await session.disconnect()
    }

    @Test("A script from a session with other settings makes the same rows, defaults and trigger order in another: catches TIMESTAMPs, backslashes or triggers changed by a script", arguments: servers)
    func settings(_ server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLLive.withScratchDatabase("settings", on: server) { plain, database in
            let maker = try await plain.openConnection(to: database)
            for statement in [
                "SET SESSION time_zone = '+00:00', sql_mode = 'NO_AUTO_VALUE_ON_ZERO'",
                "CREATE TABLE t (id INT AUTO_INCREMENT PRIMARY KEY, at TIMESTAMP NOT NULL DEFAULT '2038-01-19 03:14:07', s VARCHAR(40) DEFAULT 'a\\\\b', d DATE DEFAULT '0000-00-00')",
                "INSERT INTO t VALUES (0, '2026-11-01 05:30:00', 'C:\\\\new\\\\'' OR 1=1', '2026-01-01'), (7, '2038-01-19 03:14:07', '\\\\', '0000-00-00')",
                "CREATE TRIGGER b BEFORE INSERT ON t FOR EACH ROW SET NEW.s = CONCAT(NEW.s, 'b')", "CREATE TRIGGER a BEFORE INSERT ON t FOR EACH ROW SET NEW.s = CONCAT(NEW.s, 'a')",
                "CREATE VIEW v AS SELECT '\\\\' AS slash FROM t", "CREATE EVENT e ON SCHEDULE EVERY 1 DAY STARTS '2030-01-01 00:00:00' DISABLE DO DO 1",
            ] { _ = try await maker.execute(statement) }
            await maker.close()
            var profile = MySQLLive.profile(for: server, database: database)
            profile.sessionTimeZone = "+05:00"
            profile.sqlMode = "ANSI_QUOTES,NO_BACKSLASH_ESCAPES,STRICT_ALL_TABLES"
            let session = try await MySQLConnector(appVersion: "test").connect(profile, secrets: MySQLLive.secrets)
            func ref(_ name: String) -> RelationalObjectRef { RelationalObjectRef(database: database, schema: "", name: name) }
            let targets: [RelationalDefinitionTarget] = [.object(ref("t"), .table), .object(ref("v"), .view), .trigger(ref("t"), "a"), .trigger(ref("t"), "b"),
                                                         .other(kind: "event", database: database, schema: nil, name: "e", parent: nil)]
            do {
                let script = try await MySQLDialect(server: session.server).scriptObjects(targets, options: RelationalScriptOptions(data: .schemaAndData), session: session) { _ in }
                try await MySQLLive.withScratchDatabase("settings_copy", on: server) { copy, copyDatabase in
                    let connection = try await copy.openConnection(to: copyDatabase)
                    _ = try await connection.execute("SET SESSION time_zone = '-03:00', sql_mode = 'ANSI_QUOTES,NO_BACKSLASH_ESCAPES,NO_ZERO_DATE,STRICT_ALL_TABLES'")
                    for statement in try MySQLScript(script, options: MySQLScriptOptions(sqlMode: "")).statements {
                        await Self.checking(statement.text, "Running the script") { _ = try await connection.execute(statement.text) }
                    }
                    #expect(try await connection.query("SELECT @@SESSION.time_zone, @@SESSION.sql_mode LIKE '%NO_BACKSLASH_ESCAPES%'").rows == [["-03:00", "1"]])
                    for read in ["SELECT id, UNIX_TIMESTAMP(at), HEX(s), CAST(d AS CHAR) FROM t ORDER BY id", "SELECT HEX(slash) FROM v LIMIT 1"] {
                        let before = try await session.query(read, in: database).rows
                        #expect(try await connection.query(read).rows == before && !before.isEmpty)
                    }
                    _ = try await connection.execute("SET SESSION time_zone = '+00:00', sql_mode = ''")
                    _ = try await connection.execute("INSERT INTO t (id) VALUES (9)")
                    #expect(try await connection.query("SELECT CAST(at AS CHAR), s, CAST(d AS CHAR) FROM t WHERE id = 9").rows == [["2038-01-19 03:14:07", "a\\bba", "0000-00-00"]])
                    #expect(try await connection.query("SELECT TIME_ZONE = '+00:00' AND CAST(STARTS AS CHAR) = '2030-01-01 00:00:00' FROM information_schema.EVENTS WHERE EVENT_SCHEMA = DATABASE()").rows == [["1"]])
                    // DROP and CREATE keeps a trigger’s place.
                    let trigger = RelationalDefinitionTarget.trigger(RelationalObjectRef(database: copyDatabase, schema: "", name: "t"), "b")
                    let again = try await MySQLDialect(server: copy.server).script(.dropAndCreate, for: trigger, options: RelationalScriptOptions(), session: copy)
                    for statement in try MySQLScript(again).statements { _ = try await connection.execute(statement.text) }
                    #expect(try await MySQLCatalogReader(server: copy.server).triggers(in: copyDatabase, session: copy).map(\.name) == ["b", "a"])
                    await connection.close()
                }
            } catch {
                await session.disconnect()
                throw error
            }
            await session.disconnect()
        }
    }

    @Test("Script As ▸ Create sets the sql_mode a trigger, procedure or event was made with, the event’s time zone and UTC for a TIMESTAMP default around each CREATE, and puts the console’s own back: catches a body that reads otherwise, or a time that moves, in a console with other settings",
          arguments: servers)
    func scriptAsSettings(_ server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLLive.withScratchDatabase("script_as", on: server) { plain, database in
            let maker = try await plain.openConnection(to: database)
            for statement in [
                "SET SESSION time_zone = '+02:00', sql_mode = 'PIPES_AS_CONCAT'",
                "CREATE TABLE t (id INT PRIMARY KEY, s VARCHAR(40), at TIMESTAMP NULL DEFAULT '2030-06-01 12:00:00')",
                "CREATE TRIGGER trg BEFORE INSERT ON t FOR EACH ROW SET NEW.s = NEW.s || '!'",
                "CREATE PROCEDURE p(OUT ab VARCHAR(10)) SET ab = 'a' || 'b'",
                "CREATE EVENT e ON SCHEDULE EVERY 1 DAY STARTS '2030-01-01 00:00:00' DISABLE DO INSERT INTO t (id, s) VALUES (9, 'a' || 'b')",
                "INSERT INTO t (id, s) VALUES (1, 'x')",
            ] { _ = try await maker.execute(statement) }
            await maker.close()
            let facts = [
                "SELECT s, UNIX_TIMESTAMP(at) FROM t ORDER BY id",
                "SELECT SQL_MODE FROM information_schema.TRIGGERS WHERE TRIGGER_SCHEMA = DATABASE() AND TRIGGER_NAME = 'trg'",
                "SELECT SQL_MODE FROM information_schema.ROUTINES WHERE ROUTINE_SCHEMA = DATABASE() AND ROUTINE_NAME = 'p'",
                "SELECT SQL_MODE, TIME_ZONE, CAST(STARTS AS CHAR) FROM information_schema.EVENTS WHERE EVENT_SCHEMA = DATABASE() AND EVENT_NAME = 'e'",
            ]
            func read() async throws -> [[String?]] { try await Self.rows(facts, in: database, session: plain) }
            let before = try await read()
            #expect(before.count == 4 && before[0] == ["x!", "1906538400"] && before[1] == ["PIPES_AS_CONCAT"])
            let dialect = MySQLDialect(server: plain.server)
            let targets: [RelationalDefinitionTarget] = [
                .object(RelationalObjectRef(database: database, schema: "", name: "t"), .table),
                .routine(RelationalRoutine(database: database, schema: "", name: "p", routineID: "PROCEDURE", kind: .procedure)),
                .other(kind: "event", database: database, schema: nil, name: "e", parent: nil),
            ]
            var scripts: [String] = []
            for target in targets { scripts.append(try await dialect.script(.create, for: target, options: RelationalScriptOptions(), session: plain)) }
            try await Self.run(["DROP EVENT e", "DROP PROCEDURE p", "DROP TABLE t"], in: database, session: plain)
            // Each script runs in a console of the same connection whose settings are other ones, which stay.
            let console = try await plain.openConnection(to: database)
            let own = ["-03:00", "ANSI_QUOTES,NO_BACKSLASH_ESCAPES,STRICT_ALL_TABLES"]
            _ = try await console.execute("SET SESSION time_zone = '\(own[0])', sql_mode = '\(own[1])'")
            for script in scripts {
                for statement in try MySQLScript(script).statements {
                    await Self.checking(statement.text, "Running Script As ▸ Create") { _ = try await console.execute(statement.text) }
                }
                #expect(try await console.query("SELECT @@SESSION.time_zone, @@SESSION.sql_mode").rows == [own])
            }
            _ = try await console.execute("INSERT INTO t (id, s) VALUES (1, 'x')")
            await console.close()
            #expect(try await read() == before)
        }
    }

    @Test("An ENUM or SET label with a backslash keeps it when PuggleDB changes its column from a session with NO_BACKSLASH_ESCAPES: catches a label whose backslash the MODIFY doubles",
          arguments: servers)
    func labelsWithBackslashes(_ server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLLive.withScratchDatabase("labels", on: server) { plain, database in
            try await Self.run(["CREATE TABLE t (id INT PRIMARY KEY, e ENUM('a\\\\b','it''s\\\\','x') DEFAULT 'x', s SET('c\\\\d','y'))",
                                "INSERT INTO t VALUES (1, 'a\\\\b', 'c\\\\d,y'), (2, 'it''s\\\\', 'y')"], in: database, session: plain)
            let read = ["SELECT COLUMN_TYPE, COLUMN_COMMENT FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 't' ORDER BY ORDINAL_POSITION",
                        "SELECT HEX(e), HEX(s) FROM t ORDER BY id"]
            func rows() async throws -> [[String?]] { try await Self.rows(read, in: database, session: plain) }
            let before = try await rows()
            #expect(before.suffix(2) == [["615C62", "635C642C79"], ["697427735C", "79"]])
            var profile = MySQLLive.profile(for: server, database: database)
            profile.sqlMode = "NO_BACKSLASH_ESCAPES,STRICT_ALL_TABLES"
            let session = try await MySQLConnector(appVersion: "test").connect(profile, secrets: MySQLLive.secrets)
            do {
                let table = RelationalObjectRef(database: database, schema: "", name: "t")
                let plan = try await MySQLScripting.changePlan([.setComment(column: "e", text: "labels"), .setComment(column: "s", text: "labels")],
                                                               for: table, session: session)
                let connection = try await session.openConnection(to: database)
                for statement in plan.statements {
                    await Self.checking(statement, "Changing the comments") { _ = try await connection.execute(statement) }
                }
                await connection.close()
            } catch {
                await session.disconnect()
                throw error
            }
            await session.disconnect()
            var after = before
            after[1][1] = "labels"
            after[2][1] = "labels"
            #expect(try await rows() == after)
        }
    }
}

