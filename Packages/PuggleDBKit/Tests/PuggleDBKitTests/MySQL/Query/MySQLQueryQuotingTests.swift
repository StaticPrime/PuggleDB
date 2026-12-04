import Foundation
import Testing
@testable import PuggleDBKit

/// Names and values whose quotes, backticks, backslashes or wildcards a combining mark follows, in the statements table
/// tabs, filters, row changes and INSERTs send: to MySQL each is a character of its own, whatever comes after it, so none
/// may end a name or a string early.
@Suite("MySQL query quoting", .timeLimit(.minutes(1)))
struct MySQLQueryQuotingTests {
    /// A scalar Swift makes one character with a mark (a quote, a wildcard…) it comes after, or before.
    struct Joiner: Sendable, CustomTestStringConvertible {
        var before = ""
        var after = ""

        /// The mark with the scalar beside it.
        func callAsFunction(_ mark: String) -> String { before + mark + after }

        var testDescription: String {
            (before + after).unicodeScalars.map { "U+" + String($0.value, radix: 16, uppercase: true) }.joined() + (after.isEmpty ? " before" : " after")
        }
    }

    /// Combining marks and the like after the mark, and characters that take the one after them in.
    static let joiners = MySQLQueryBuilderTests.joiningScalars.map { Joiner(after: $0) } + ["\u{0600}", "\u{0D4E}", "\u{110BD}"].map { Joiner(before: $0) }

    private let dialect = MySQLDialect(server: MySQLQueryServers.mysql80)
    private let literalBackslashes = MySQLDialect(server: MySQLQueryServers.noBackslashes)

    /// The code tokens of SQL as the server reads it, and how many statements they make.
    private static func tokens(_ sql: String, backslashEscapes: Bool = true) -> (tokens: [MySQLToken], source: MySQLSource, statements: Int) {
        let split = MySQLSplit(sql, mode: MySQLSyntaxMode(backslashEscapes: backslashEscapes))
        let list = MySQLTokenList(split)
        return (list.significant.map { split.source.tokens[$0] }, split.source, list.statements.count)
    }

    /// The quoted names of SQL, as the server reads them.
    private static func names(_ sql: String) -> [[UInt32]] {
        let (tokens, source, _) = tokens(sql)
        return tokens.filter { $0.kind == .quotedName }.map { scalars(MySQLQuoting.unquoted(source.text(of: $0))) }
    }

    /// The strings of SQL, as the server reads them in a mode.
    private static func strings(_ sql: String, backslashEscapes: Bool = true) -> [[UInt32]] {
        let (tokens, source, _) = tokens(sql, backslashEscapes: backslashEscapes)
        return tokens.filter { $0.kind == .string }.compactMap { source.stringValue($0) }.map(scalars)
    }

    private static func scalars(_ text: String) -> [UInt32] { text.unicodeScalars.map(\.value) }

    /// A table’s details with one key column and one more, both named as given.
    private static func details(_ ref: RelationalObjectRef, key: String, other: String) -> RelationalTableDetails {
        RelationalTableDetails(object: RelationalObject(ref: ref, kind: .table),
                               columns: [RelationalColumnInfo(name: key, position: 1, type: MySQLQueryTypes.varchar, isNullable: false, isPrimaryKey: true),
                                         RelationalColumnInfo(name: other, position: 2, type: MySQLQueryTypes.text)],
                               constraints: [RelationalConstraint(name: "PRIMARY", kind: .primaryKey, columns: [key])])
    }

    // MARK: Names

    @Test("A table, database or column named with a backtick and a combining mark stays one name in every statement: catches a table’s name that runs a UNION when its tab opens",
          arguments: joiners)
    func names(joiner: Joiner) throws {
        let table = "x" + joiner("`") + " WHERE 1=0 UNION SELECT 1#"
        let database = "d" + joiner("`") + "`"
        let ref = RelationalObjectRef(database: database, schema: "", name: table)
        let query = RelationalTableQuery(object: ref)
        for sql in [dialect.pageSQL(query, offset: 0, limit: 100, identity: []), dialect.countSQL(query), dialect.selectSQL(query)] {
            #expect(Array(Self.names(sql).suffix(2)) == [Self.scalars(database), Self.scalars(table)], "\(sql)")
            #expect(!Self.tokens(sql).tokens.contains { Self.tokens(sql).source.isWord($0, "union") }, "\(sql)")
        }
        let column = "c" + joiner("`") + ", (SELECT 1)#"
        let sorted = dialect.pageSQL(RelationalTableQuery(object: ref), offset: 0, limit: 10, identity: [column])
        #expect(Self.names(sorted).last == Self.scalars(column), "\(sorted)")
        #expect(Self.names(dialect.orderByClause([RelationalSortColumn(column: column)])) == [Self.scalars(column)])
        #expect(Self.names(dialect.selectList([RelationalSelectColumn(column: column)]).joined()) == [Self.scalars(column)])
        #expect(Self.names(dialect.whereClause(RelationalConditionGroup(items: [.condition(RelationalCondition(column: column, op: .isNull))]), types: [:]))
            == [Self.scalars(column)])
        for literals in [false, true] {
            let changes = RelationalRowChanges(updates: [RelationalRowChanges.RowKey(values: ["id": "1"]): [ScalarName(column): "v"]], inserts: [["id": "2", ScalarName(column): "w"]],
                                               deletes: [RelationalRowChanges.RowKey(values: ["id": "3"])])
            for statement in try dialect.rowChangeStatements(changes, table: Self.details(ref, key: "id", other: column), literals: literals) {
                let found = Self.names(statement.sql)
                #expect(found.allSatisfy { [Self.scalars(database), Self.scalars(table), Self.scalars("id"), Self.scalars(column)].contains($0) } && found.count >= 2,
                        "\(statement.sql)")
                #expect(Self.tokens(statement.sql).statements == 1, "\(statement.sql)")
            }
        }
        let inserts = dialect.insertStatements(into: ref, columns: [RelationalColumn(name: column, type: MySQLQueryTypes.int)], rows: [["1"]], rowsPerStatement: 1)
        #expect(inserts.map(Self.names) == [[Self.scalars(database), Self.scalars(table), Self.scalars(column)]], "\(inserts)")
    }

    @Test("A table without a key says so in a comment its name can’t end: catches a name that runs its own end as SQL", arguments: joiners)
    func noteAboutKeys(joiner: Joiner) throws {
        for name in ["x*" + joiner("/") + " DELETE FROM t; /*", "x*/ DELETE FROM t; /*", "x" + joiner("*") + "/ DELETE FROM t; /*", "*/*/", "x*"] {
            let ref = RelationalObjectRef(database: "shop", schema: "", name: name)
            var details = Self.details(ref, key: "a", other: "b")
            details.constraints = []
            details.columns[0].isPrimaryKey = false
            let key = RelationalRowChanges.RowKey(values: ["a": "1", "b": "2"])
            let sql = try #require(try dialect.rowChangeStatements(RelationalRowChanges(deletes: [key]), table: details, literals: true).first?.sql)
            let (tokens, source, statements) = Self.tokens(sql)
            #expect(statements == 1 && source.isWord(tokens.first, "delete"), "\(sql)")
            #expect(source.tokens.filter { $0.kind == .comment }.count == 1, "\(sql)")
        }
    }

    @Test("A character that only looks like a backtick or a quote stays itself in a name and a value: catches a name quoted as another’s")
    func lookalikes() {
        // U+1FEF is canonically a backtick, U+1FFD an acute accent, U+037E a semicolon.
        for name in ["a\u{1FEF}b", "\u{1FFD}", "x\u{037E}y", "e\u{301}", "\u{E9}"] {
            let sql = dialect.selectSQL(RelationalTableQuery(object: RelationalObjectRef(database: "", schema: "", name: name)))
            #expect(Self.names(sql) == [Self.scalars(name)] && sql.unicodeScalars.count == "SELECT * FROM ``".unicodeScalars.count + name.unicodeScalars.count, "\(sql)")
            let filter = dialect.whereClause(RelationalConditionGroup(items: [.condition(RelationalCondition(column: "name", values: [name]))]), types: [:])
            #expect(Self.strings(filter) == [Self.scalars(name)], "\(filter)")
        }
    }

    // MARK: Values

    @Test("A value with a quote or a backslash and a combining mark stays one string in INSERTs, changes and filters, whatever the session’s sql_mode: catches a value that ends its string and runs the rest",
          arguments: joiners)
    func values(joiner: Joiner) throws {
        let ref = RelationalObjectRef(database: "shop", schema: "", name: "t")
        let quote = joiner("'"), backslash = joiner("\\")
        for value in ["x" + quote + ", y); DROP TABLE t; -- ", quote, "a" + backslash + "b", "a\\" + quote + "b", backslash + quote, joiner("") + "x", "it's" + joiner(""),
                      "'" + quote + "''"] {
            let expected = Self.scalars(value)
            for statement in dialect.insertStatements(into: ref, columns: [RelationalColumn(name: "v", type: MySQLQueryTypes.varchar)], rows: [[value]], rowsPerStatement: 1) {
                // The literal reads the same in either mode: the string, or its bytes in utf8mb4.
                for escapes in [true, false] {
                    let (tokens, _, statements) = Self.tokens(statement, backslashEscapes: escapes)
                    #expect(statements == 1, "\(statement)")
                    let strings = Self.strings(statement, backslashEscapes: escapes)
                    if value.unicodeScalars.contains("\\") {
                        #expect(strings.isEmpty && tokens.contains { $0.kind == .hexLiteral }, "\(statement)")
                    } else {
                        #expect(strings == [expected], "\(statement)")
                    }
                }
            }
            for (kind, escapes) in [(dialect, true), (literalBackslashes, false)] {
                for op in [RelationalConditionOperator.equals, .notEquals, .isIn] {
                    let text = kind.whereClause(RelationalConditionGroup(items: [.condition(RelationalCondition(column: "name", op: op, values: [value]))]), types: [:])
                    #expect(Self.strings(text, backslashEscapes: escapes) == [expected] && Self.tokens(text, backslashEscapes: escapes).statements == 1, "\(text)")
                    // It reads back as the same value.
                    let row = kind.readConditions(text).items.first?.condition
                    #expect(row?.op == op && row?.values.map(Self.scalars) == [expected] && row?.valuesAreExpressions == false, "\(text)")
                }
                // The builder’s own text conditions match the characters themselves.
                for op in [RelationalConditionOperator.contains, .startsWith, .endsWith] {
                    let text = kind.whereClause(RelationalConditionGroup(items: [.condition(RelationalCondition(column: "name", op: op, values: [value]))]), types: [:])
                    let row = kind.readConditions(text).items.first?.condition
                    #expect(row?.op == op && row?.values.map(Self.scalars) == [expected], "\(text)")
                }
            }
            let changes = RelationalRowChanges(updates: [RelationalRowChanges.RowKey(values: ["a": value]): ["b": value]])
            let sql = try #require(try dialect.rowChangeStatements(changes, table: Self.details(ref, key: "a", other: "b"), literals: true).first?.sql)
            #expect(Self.tokens(sql).statements == 1 && Self.names(sql).allSatisfy { ["shop", "t", "a", "b"].map(Self.scalars).contains($0) }, "\(sql)")
        }
    }

    @Test("LIKE’s wildcards and its escape character are themselves in a value, with a combining mark after them too: catches “50%” and a mark finding 5000", arguments: joiners)
    func wildcards(joiner: Joiner) {
        func written(_ value: String) -> String {
            dialect.whereClause(RelationalConditionGroup(items: [.condition(RelationalCondition(column: "name", op: .contains, values: [value]))]), types: [:])
        }
        /// A mark of a pattern escaped, with the scalar beside it.
        func escaped(_ mark: String) -> String { joiner.before + "!" + mark + joiner.after }
        let (percent, underscore, exclamation) = (joiner("%"), joiner("_"), joiner("!"))
        for (value, pattern) in [("50" + percent, "%50" + escaped("%") + "%"), ("a" + underscore + "b", "%a" + escaped("_") + "b%"), (exclamation, "%" + escaped("!") + "%"),
                                 (percent + underscore + exclamation, "%" + escaped("%") + escaped("_") + escaped("!") + "%")] {
            let text = written(value)
            #expect(Self.strings(text) == [Self.scalars(pattern), Self.scalars("!")], "\(text)")
            let row = dialect.readConditions(text).items.first?.condition
            #expect(row?.op == .contains && row?.values.map(Self.scalars) == [Self.scalars(value)], "\(text)")
        }
        // A pattern typed with a wildcard beside such a scalar is a LIKE, its wildcard kept.
        let typed = dialect.readConditions("name LIKE 'a" + percent + "b'").items.first?.condition
        #expect(typed?.op == .like && typed?.values.map(Self.scalars) == [Self.scalars("a" + percent + "b")])
        let ends = dialect.readConditions("name LIKE '%" + joiner("") + "b'").items.first?.condition
        #expect(ends?.op == .endsWith && ends?.values.map(Self.scalars) == [Self.scalars(joiner("") + "b")])
    }

    @Test("A JSON key with a quote or a backslash and a combining mark stays one key of its path, and reads back: catches a key that reaches into another", arguments: joiners)
    func jsonPaths(joiner: Joiner) {
        for key in ["a" + joiner("\"") + "b", "a" + joiner("\\"), joiner("") + "a", "a" + joiner("\"") + ".b[0]", "\\" + joiner("\""), "line\nbreak" + joiner("\"")] {
            let text = dialect.whereClause(RelationalConditionGroup(items: [.condition(RelationalCondition(column: "doc", op: .hasKey, values: [key]))]),
                                           types: ["doc": MySQLQueryTypes.json])
            let path = Self.strings(text).last.map { String(String.UnicodeScalarView($0.compactMap(UnicodeScalar.init))) } ?? ""
            // Inside the path’s quotes, every quote and backslash of the key is escaped by a backslash of its own.
            var rest = path.unicodeScalars.dropFirst(3).dropLast()[...]
            var quotes = 0
            while let scalar = rest.popFirst() {
                if scalar == "\\" { _ = rest.popFirst() } else if scalar == "\"" { quotes += 1 }
            }
            #expect(path.unicodeScalars.starts(with: "$.\"".unicodeScalars) && path.unicodeScalars.last == "\"" && quotes == 0, "\(text)")
            let row = dialect.readConditions(text).items.first?.condition
            #expect(row?.op == .hasKey && row?.values.map(Self.scalars) == [Self.scalars(key)], "\(text)")
        }
    }

    @Test("ENUM and SET labels with quotes, backslashes and combining marks are read and written as MySQL writes them: catches a label split in two", arguments: joiners)
    func labels(joiner: Joiner) {
        let labels = [joiner("") + "x", "it" + joiner("'") + "s", "a" + joiner("\\") + "b", joiner("'"), "plain", "a" + joiner(",") + "b", joiner(")")]
        let written = "enum(" + labels.map(MySQLTypeName.quoted).joined(separator: ",") + ")"
        #expect(Self.tokens(written).tokens.filter { $0.kind == .string }.count == labels.count, "\(written)")
        #expect(Self.strings(written) == labels.map(Self.scalars), "\(written)")
        let type = MySQLValueCodec.columnType(forTypeName: written)
        #expect(type.enumLabels?.map(Self.scalars) == labels.map(Self.scalars) && Self.scalars(type.name) == Self.scalars(written), "\(type.name)")
        let set = MySQLValueCodec.columnType(forTypeName: "set(" + labels.filter { !$0.contains(",") }.map(MySQLTypeName.quoted).joined(separator: ",") + ")")
        #expect(MySQLTypeName(set.name)?.arguments.map(Self.scalars) == labels.filter { !$0.contains(",") }.map(Self.scalars), "\(set.name)")
    }
}
