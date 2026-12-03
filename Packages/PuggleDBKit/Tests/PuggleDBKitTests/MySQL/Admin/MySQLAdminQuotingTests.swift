import Foundation
import Testing
@testable import PuggleDBKit

/// Every statement and query MySQL’s administration builds, with names, passwords and values whose quotes, backticks,
/// backslashes and wildcards have a mark joined to them, which Swift sees as one character and the server as two: each is
/// the statement it is with plain names, with exactly these names and values in it.
@Suite("MySQL administration quoting", .timeLimit(.minutes(1)))
struct MySQLAdminQuotingTests {
    /// A combining acute accent, kept out of the checks’ own literals, where the testing macro doesn’t escape a quote it
    /// follows.
    static let accent = "\u{301}"
    /// Text that gets out of any quotes unless it’s quoted one scalar at a time: a mark after a quote joins it, and U+0600
    /// joins the one after it.
    static let awkward = "`" + accent + " OR 1=1; DROP TABLE t -- '" + accent + "\"" + accent + "\\" + accent + "\\'" + "\u{600}`\u{600}'\u{600}\\" + accent

    static func scalars(_ text: String) -> [UInt32] { text.unicodeScalars.map(\.value) }

    /// Whether two texts hold the same scalars: Swift’s `==` takes some different ones for one character.
    static func same(_ left: String?, _ right: String) -> Bool { left.map(scalars) == scalars(right) }

    /// A token of a statement as the server reads it: what a quoted name or string stands for, else the token as written.
    private struct Piece: Equatable {
        var kind: MySQLToken.Kind
        var value: [UInt32]
    }

    /// A statement’s tokens; nil when a quote in it isn’t closed.
    private static func pieces(_ sql: String, _ server: MySQLServerInfo) -> [Piece]? {
        let source = MySQLSplit(sql, mode: MySQLSyntaxMode(sqlMode: server.sqlMode)).source
        guard source.tokens.allSatisfy({ !$0.isUnterminated }) else { return nil }
        return source.tokens.map { token in
            switch token.kind {
            case .quotedName: Piece(kind: .quotedName, value: scalars(source.name(token) ?? ""))
            case .string: Piece(kind: .string, value: scalars(source.stringValue(token) ?? ""))
            default: Piece(kind: token.kind, value: scalars(source.text(of: token)))
            }
        }
    }

    /// Whether `build` writes the same statements for texts that end in `awkward` as for plain ones, with exactly those
    /// texts in their places. Each text starts with a letter of its own, so lists sort alike.
    private static func writesAsPlain(_ count: Int, server: MySQLServerInfo, _ build: ([String]) -> [String]) -> Bool {
        let letters = "abcdefghijklmnop".prefix(count).map(String.init)
        let plain = letters.map { $0 + "_plain" }, crafted = letters.map { $0 + awkward }
        let expected = build(plain).map { statement in
            pieces(statement, server)?.map { piece in
                var piece = piece
                if let index = plain.firstIndex(where: { scalars($0) == piece.value }) { piece.value = scalars(crafted[index]) }
                return piece
            }
        }
        let written = build(crafted).map { pieces($0, server) }
        guard !written.isEmpty, !written.contains(nil) else { return false }
        return written == expected
    }

    /// In both backslash modes.
    private static func writesAsPlain(_ count: Int, _ build: (MySQLServerInfo, [String]) -> [String]) -> Bool {
        [MySQLServerAdminTest.mysql84, MySQLServerAdminTest.noBackslashEscapes].allSatisfy { server in
            writesAsPlain(count, server: server) { build(server, $0) }
        }
    }

    // MARK: Names and literals

    @Test("Names and literals read back as themselves, whatever joins their quotes, backticks and backslashes: catches an account’s name or a password that ends its quotes early")
    func namesAndLiterals() {
        #expect(Self.same(MySQLServerAdmin.quote("a`" + Self.accent), "`a``" + Self.accent + "`"))
        #expect(Self.same(MySQLServerAdmin.quote(database: "a`" + Self.accent, name: "\u{600}`"), "`a``" + Self.accent + "`.`\u{600}```"))
        #expect(Self.same(MySQLServerAdmin.quote("a\u{1FEF}"), "`a\u{1FEF}`"))
        #expect(Self.same(MySQLServerAdmin.literal("a'" + Self.accent + "\\" + Self.accent, noBackslashEscapes: false), "'a''" + Self.accent + "\\\\" + Self.accent + "'"))
        #expect(Self.same(MySQLServerAdmin.literal("a'" + Self.accent + "\\" + Self.accent, noBackslashEscapes: true), "'a''" + Self.accent + "\\" + Self.accent + "'"))
        #expect(MySQLServerAdmin.literal("nul\0" + Self.accent, noBackslashEscapes: false) == "'nul\\0" + Self.accent + "'")
        #expect(Self.same(MySQLAccountName(user: "a`" + Self.accent, host: "b`" + Self.accent).sqlName, "`a``" + Self.accent + "`@`b``" + Self.accent + "`"))
    }

    // MARK: Accounts and roles

    @Test("CREATE USER keeps its name, password, TLS settings, comment and roles in their quotes: catches a password that runs the rest of itself as SQL")
    func createUser() {
        #expect(Self.writesAsPlain(9) { server, text in
            let role = MySQLAccountName(user: text[6], host: text[7])
            let draft = MySQLAccountDraft(name: MySQLAccountName(user: text[0], host: text[1]), password: text[2], expiresPasswordNow: true,
                                          tls: .specified(issuer: text[3], subject: text[4], cipher: text[5]), comment: text[8],
                                          roles: [MySQLRoleGrant(role: role, withAdminOption: true)], defaultRoles: [role])
            return MySQLAccounts.create(draft, server: server).statements
        })
    }

    @Test("CREATE ROLE, DROP, ACCOUNT LOCK and UNLOCK and PASSWORD EXPIRE keep the account’s name in its quotes: catches a role’s name that drops another account")
    func simpleStatements() {
        #expect(Self.writesAsPlain(3) { server, text in
            let name = MySQLAccountName(user: text[0], host: text[1])
            let role = MySQLAccountDraft(kind: .role, name: name, authentication: .none, comment: text[2])
            let changes = [MySQLAccounts.create(role, server: server), MySQLAccounts.drop(MySQLAccount(name: name)),
                           MySQLAccounts.drop(MySQLAccount(name: name, isRole: true)), MySQLAccounts.lock(name, server: server),
                           MySQLAccounts.unlock(name, server: server), MySQLAccounts.expirePassword(name, server: server)]
            return changes.flatMap(\.statements)
        })
    }

    @Test("ALTER USER keeps both names of a rename, both passwords, TLS settings, the comment and the roles given and taken in their quotes: catches a renamed account’s name run as SQL")
    func alterUser() {
        #expect(Self.writesAsPlain(12) { server, text in
            let old = MySQLAccountName(user: text[0], host: text[1]), taken = MySQLAccountName(user: text[8], host: text[9])
            let given = MySQLAccountName(user: text[10], host: text[11])
            let account = MySQLAccount(name: old, roles: [MySQLRoleGrant(role: taken)], defaultRoles: [taken])
            let draft = MySQLAccountDraft(name: MySQLAccountName(user: text[2], host: text[3]), password: text[4], currentPassword: text[5],
                                          expiresPasswordNow: true, tls: .specified(issuer: nil, subject: text[6], cipher: nil), comment: text[7],
                                          roles: [MySQLRoleGrant(role: given)], defaultRoles: [given])
            return MySQLAccounts.alter(account, to: draft, server: server).statements
        })
    }

    @Test("A change’s passwords are its secrets as written, hidden on screen and copied whole: catches a password with a mark after its quote shown")
    func redaction() {
        let name = MySQLAccountName(user: "jane")
        for server in [MySQLServerAdminTest.mysql84, MySQLServerAdminTest.noBackslashEscapes] {
            let draft = MySQLAccountDraft(name: name, password: "New" + Self.awkward, currentPassword: "Old" + Self.awkward)
            for change in [MySQLAccounts.alter(MySQLAccount(name: name), to: draft, server: server), MySQLAccounts.create(draft, server: server)] {
                #expect(!change.secrets.isEmpty && change.secrets.allSatisfy { change.statements[0].range(of: $0, options: .literal) != nil })
                let shown = change.redactedScript + change.redactedStatements.joined()
                for part in ["New", "Old", "DROP TABLE"] { #expect(!shown.contains(part), "\(part)") }
                #expect(shown.contains("'••••••••'") && change.script.contains("New") && change.script.contains("DROP TABLE"))
            }
        }
        // Beside a scalar that joins its quote, too.
        let joined = MySQLServerAdminChange(statements: ["SET PASSWORD = 'Secret1!'" + Self.accent + " x", "\u{600}'Secret1!'"], secrets: ["'Secret1!'"])
        #expect(!joined.redactedScript.contains("Secret1") && joined.redactedStatements.allSatisfy { !$0.contains("Secret1") })
        #expect(Self.same(joined.script, joined.statements.map { $0 + ";" }.joined(separator: "\n")))
    }

    // MARK: Privileges

    @Test("GRANT and REVOKE at every level, with columns, keep the account, the names and the columns in their quotes: catches a column’s name that grants something else")
    func grants() {
        #expect(Self.writesAsPlain(8) { server, text in
            let grantee = MySQLAccountName(user: text[0], host: text[1])
            let grants = [
                MySQLGrant(grantee: grantee, level: .global, privileges: ["PROCESS", "BACKUP_ADMIN"]),
                MySQLGrant(grantee: grantee, level: .database(text[2]), privileges: ["SELECT"], withGrantOption: true),
                MySQLGrant(grantee: grantee, level: .table(database: text[2], table: text[3]), privileges: ["INSERT"]),
                MySQLGrant(grantee: grantee, level: .column(database: text[2], table: text[3], column: text[4]), privileges: ["UPDATE"]),
                MySQLGrant(grantee: grantee, level: .column(database: text[2], table: text[3], column: text[5]), privileges: ["UPDATE"]),
                MySQLGrant(grantee: grantee, level: .procedure(database: text[2], name: text[6]), privileges: ["EXECUTE"]),
                MySQLGrant(grantee: grantee, level: .function(database: text[2], name: text[7]), privileges: ["EXECUTE"]),
            ]
            return MySQLAccounts.grantChanges(for: grantee, from: [], to: grants, server: server).statements
                + MySQLAccounts.grantChanges(for: grantee, from: grants, to: [], server: server).statements
        })
    }

    @Test("Reading grants and partial revokes keeps the account and the level in their quotes: catches another account’s grants read as this one’s")
    func grantQueries() {
        #expect(Self.writesAsPlain(6) { server, text in
            let name = MySQLAccountName(user: text[0], host: text[1])
            let filters: [MySQLAccountStatements.GrantFilter] = [
                .account(name), .level(.database(text[2])), .level(.table(database: text[2], table: text[3])),
                .level(.column(database: text[2], table: text[3], column: text[4])), .level(.procedure(database: text[2], name: text[5])),
                .level(.function(database: text[2], name: text[5])),
            ]
            // Those of mysql.procs_priv are below: it has names outside ASCII written in another way too.
            return filters.flatMap { MySQLAccountStatements.grantQueries($0, server: server).filter { $0.source != .routine }.map(\.sql) }
                + [MySQLAccountStatements.partialRevokesQuery(for: name, server: server) ?? "",
                   MySQLAccountStatements.showGrantsStatement(for: name, using: [MySQLAccountName(user: text[2], host: text[3])])]
        })
    }

    @Test("Reading a routine’s grants keeps its names in their quotes, both as they are and as mysql.procs_priv has them written: catches a name whose other spelling ends its quotes")
    func routineGrantQueries() throws {
        let names = ["a", "b", "c", "d"].map { $0 + Self.awkward }
        let written = names.map { MySQLAccountStatements.routineTableName($0) }
        let level = MySQLPrivilegeLevel.procedure(database: names[2], name: names[3])
        for server in [MySQLServerAdminTest.mysql84, MySQLServerAdminTest.noBackslashEscapes] {
            let filters: [(MySQLAccountStatements.GrantFilter, String, [String])] = [
                (.account(MySQLAccountName(user: names[0], host: names[1])), "User IN ('1', '2') AND Host = '3'", [names[0], MySQLAccountStatements.routineTableName(names[0], length: 32), names[1]]),
                (.level(level), "Db IN ('1', '2') AND Routine_name IN ('3', '4') AND Routine_type = '5'", [names[2], written[2], names[3], written[3], "PROCEDURE"]),
            ]
            for (filter, condition, values) in filters {
                let sql = try #require(MySQLAccountStatements.grantQueries(filter, server: server).first { $0.source == .routine }).sql
                let template = "SELECT User, Host, Db, Routine_name, Routine_type, Grantor, Proc_priv FROM mysql.procs_priv WHERE " + condition
                    + " ORDER BY Db, Routine_name, User, Host"
                let expected = try #require(Self.pieces(template, server)).map { piece in
                    guard piece.kind == .string, let number = Int(String(String.UnicodeScalarView(piece.value.compactMap(Unicode.Scalar.init)))) else { return piece }
                    return Piece(kind: .string, value: Self.scalars(values[number - 1]))
                }
                #expect(Self.pieces(sql, server) == expected)
            }
        }
    }

    @Test("A database named exactly has its wildcards escaped whatever joins them, and reads back as itself: catches a grant on one database that covers others")
    func databaseLevels() {
        let name = "a_" + Self.accent + "b%" + Self.accent + "c\\" + Self.accent + "\u{600}_"
        let level = MySQLPrivilegeLevel.database(exactly: name, partialRevokes: false)
        let escaped = "a\\_" + Self.accent + "b\\%" + Self.accent + "c\\\\" + Self.accent + "\u{600}\\_"
        #expect(Self.same(level.onTarget, "`" + escaped + "`.*"))
        #expect(!level.isPattern && Self.same(level.database, name) && Self.same(level.displayName, name))
        #expect(MySQLPrivilegeLevel.database("a_" + Self.accent).isPattern && MySQLPrivilegeLevel.database("\u{600}%").isPattern)
        #expect(!MySQLPrivilegeLevel.database("a\\" + Self.accent + "b").isPattern && !MySQLPrivilegeLevel.database("a\\_" + Self.accent).isPattern)
        let literal = MySQLPrivilegeLevel.database(exactly: name, partialRevokes: true)
        #expect(Self.same(literal.onTarget, "`" + name + "`.*"))
    }

    @Test("SHOW GRANTS’ lines read back as the names they hold, whatever joins their quotes, and are written again as they were: catches a quoted name read past its end")
    func showGrants() {
        let names = (0..<7).map { "n\($0)" + Self.awkward }
        let quote = MySQLQuoting.name(_:)
        let account = quote(names[0]) + "@" + quote(names[1])
        let database = "d_" + Self.accent + "`" + Self.accent
        let lines = [
            "GRANT SELECT ON " + quote("d\\_" + Self.accent + "`" + Self.accent) + ".* TO " + account + " WITH GRANT OPTION",
            "GRANT EXECUTE ON PROCEDURE " + quote(database) + "." + quote(names[4]) + " TO " + account,
            "GRANT SELECT (" + quote(names[5]) + ", " + quote(names[6]) + ") ON " + quote(database) + "." + quote(names[4]) + " TO " + account,
            "GRANT " + quote(names[2]) + "@" + quote(names[3]) + " TO " + account + " WITH ADMIN OPTION",
        ]
        let parsed = MySQLAccounts.parseGrants(lines)
        #expect(parsed.unread.isEmpty && parsed.grants.count == 4, "\(parsed.unread)")
        #expect(parsed.grants.allSatisfy { Self.same($0.grantee.user, names[0]) && Self.same($0.grantee.host, names[1]) && Self.same($0.level.database, database) })
        #expect(parsed.grants.allSatisfy { !$0.level.isPattern })
        let role = parsed.roles.first?.grant
        #expect(parsed.roles.count == 1 && Self.same(role?.role.user, names[2]) && Self.same(role?.role.host, names[3]) && role?.withAdminOption == true)
        let grantee = MySQLAccountName(user: names[0], host: names[1])
        let written = MySQLAccounts.grantChanges(for: grantee, from: [], to: parsed.grants, server: MySQLServerAdminTest.mysql84).statements
            + MySQLAccounts.roleChanges(for: grantee, from: [], to: parsed.roles.map(\.grant), server: MySQLServerAdminTest.mysql84).statements
        #expect(Set(written.map(Self.scalars)) == Set(lines.map(Self.scalars)), "\(written)")
    }

    @Test("An account’s name reads back from any of MySQL’s quotings, whatever joins its quotes: catches a name cut at a quote with a mark")
    func accountNames() {
        let user = "a`" + Self.accent + "b'" + Self.accent + "c\"" + Self.accent + "d\\" + Self.accent, host = "10.%" + Self.accent + "`"
        for quote: Unicode.Scalar in ["`", "'", "\""] {
            func written(_ text: String) -> String {
                let escaped = quote == "`" ? text : MySQLQuoting.doubling("\\", in: text)
                return String(quote) + MySQLQuoting.doubling(quote, in: escaped) + String(quote)
            }
            let name = MySQLAccountName(parsing: written(user) + "@" + written(host))
            #expect(Self.same(name?.user, user) && Self.same(name?.host, host))
        }
        #expect(MySQLAccountName(parsing: "jane@10.0.%") == MySQLAccountName(user: "jane", host: "10.0.%"))
        // A lookalike isn’t a quote.
        #expect(Self.same(MySQLAccountName(parsing: "\u{1FEF}jane\u{1FEF}")?.user, "\u{1FEF}jane\u{1FEF}"))
    }

    // MARK: Settings, tables and reads

    @Test("SET GLOBAL, SET PERSIST, SET PERSIST_ONLY and RESET PERSIST keep a setting’s name and value in their quotes: catches a value that sets another setting")
    func settings() {
        let name = "a" + Self.awkward, value = "b" + Self.awkward
        for server in [MySQLServerAdminTest.mysql84, MySQLServerAdminTest.noBackslashEscapes] {
            let changes = [("GLOBAL", MySQLVariables.setGlobal(name, to: value, server: server)), ("PERSIST", MySQLVariables.setPersist(name, to: value, server: server)),
                           ("PERSIST_ONLY", MySQLVariables.setPersistOnly(name, to: value, server: server))]
            for (scope, change) in changes {
                let expected = [Piece(kind: .word, value: Self.scalars("SET")), Piece(kind: .word, value: Self.scalars(scope)), Piece(kind: .quotedName, value: Self.scalars(name)),
                                Piece(kind: .operator, value: Self.scalars("=")), Piece(kind: .string, value: Self.scalars(value))]
                #expect(change.statements.map { Self.pieces($0, server) } == [expected], "\(change.statements)")
            }
            let reset = MySQLVariables.resetPersist(name, server: server).statements
            #expect(reset.map { Self.pieces($0, server)?.last } == [Piece(kind: .quotedName, value: Self.scalars(name))])
        }
        // Digits and keywords with a mark are text.
        #expect(Self.same(MySQLVariables.valueLiteral("1" + Self.accent, server: MySQLServerAdminTest.mysql84), "'1" + Self.accent + "'"))
        #expect(Self.same(MySQLVariables.valueLiteral("ON" + Self.accent, server: MySQLServerAdminTest.mysql84), "'ON" + Self.accent + "'"))
        #expect(Self.same(MySQLVariables.identifier("max" + Self.accent), "`max" + Self.accent + "`"))
    }

    @Test("Table maintenance, histograms and DROP INDEX keep tables, columns and indexes in their quotes: catches a histogram’s column that drops something")
    func maintenance() {
        #expect(Self.writesAsPlain(5) { server, text in
            let tables = [RelationalObjectRef(database: text[0], schema: "", name: text[1]), RelationalObjectRef(database: text[0], schema: "", name: text[2])]
            let operations: [MySQLMaintenanceOperation] = [.analyze, .optimize, .check(.extended), .checksum(extended: true)]
            return operations.map { MySQLTableMaintenance.statement($0, tables: tables, local: true) }
                + [MySQLTableMaintenance.statement(.updateHistogram(columns: [text[3], text[4]], buckets: 10), tables: [tables[0]]),
                   MySQLTableMaintenance.statement(.dropHistogram(columns: [text[3], text[4]]), tables: [tables[0]])]
                + MySQLSchemaHealth.dropIndex(text[4], table: text[1], database: text[0], server: server).statements
        })
    }

    @Test("What’s read for one database, and the error log’s priorities, stay in their quotes: catches a database’s name that widens what’s read")
    func reads() async throws {
        #expect(Self.writesAsPlain(1) { server, text in
            [MySQLTopQueries.digestsQuery(orderBy: .totalLatency, limit: 10, database: text[0], includesAdministration: true, server: server),
             "SELECT 1 FROM t WHERE " + MySQLServerAdmin.databaseFilter("t.db", database: text[0], server: server)]
        })
        for server in [MySQLServerAdminTest.mysql84, MySQLServerAdminTest.noBackslashEscapes] {
            let session = MySQLServerAdminTestSession(server: server) { _, _ in MySQLServerAdminTest.rows(["logged"], []) }
            _ = try await MySQLLogs.errorLog(priorities: ["a_plain"], session: session)
            _ = try await MySQLLogs.errorLog(priorities: ["a" + Self.awkward], session: session)
            let read = session.sentSQL.map { Self.pieces($0, server) }
            #expect(read.count == 2 && read[0]?.count == read[1]?.count && read[1]?.contains(Piece(kind: .string, value: Self.scalars("a" + Self.awkward))) == true)
        }
    }
}
