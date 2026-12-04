import Foundation
import Testing
@testable import PuggleDBKit

/// A scalar Swift makes one character with the mark (a quote, a backslash, a wildcard…) beside it, where the server sees
/// two.
struct PGJoiner: Sendable, CustomTestStringConvertible {
    var before = ""
    var after = ""

    /// The mark with the scalar beside it.
    func callAsFunction(_ mark: String) -> String { before + mark + after }

    var testDescription: String {
        (before + after).unicodeScalars.map { "U+" + String($0.value, radix: 16, uppercase: true) }.joined() + (after.isEmpty ? " before" : " after")
    }

    /// Accents, a variation selector, a joiner, a keycap, a skin tone and a tag, which join what they come after, and
    /// number signs (Arabic, Malayalam, Kaithi), which join what comes after them.
    static let all = ["\u{300}", "\u{301}", "\u{FE0F}", "\u{200C}", "\u{20E3}", "\u{1F3FB}", "\u{E0061}"].map { PGJoiner(after: $0) }
        + ["\u{600}", "\u{D4E}", "\u{110BD}"].map { PGJoiner(before: $0) }
}

/// SQL as the server reads it, a Unicode scalar at a time.
enum PGServerReading {
    /// A combining acute accent, kept out of the checks’ own literals, where a quote or a backslash before it would join
    /// it.
    static let accent = "\u{301}"

    /// A text’s scalars: Swift’s `==` takes texts written with other scalars for the same when they show the same.
    static func scalars(_ text: String) -> [UInt32] { text.unicodeScalars.map(\.value) }

    /// The quoted names of SQL.
    static func names(_ sql: String) -> [[UInt32]] {
        let source = PGSource(sql)
        return source.tokens.filter { $0.kind == .quotedIdentifier }.map { scalars(ScalarText.unquoted(source.text(of: $0), open: "\"", close: "\"")) }
    }

    /// The plain strings (`'…'`) of SQL.
    static func strings(_ sql: String) -> [[UInt32]] {
        let source = PGSource(sql)
        return source.tokens.filter { $0.kind == .string }.map { scalars(ScalarText.unquoted(source.text(of: $0), open: "'", close: "'")) }
    }

    /// How many statements SQL is, when each of its quotes is closed; 0 when one isn’t.
    static func statements(_ sql: String) -> Int {
        PGSource(sql).tokens.contains(where: \.isUnterminated) ? 0 : PGStatements.statements(in: sql).count
    }
}

/// Names and values whose quotes have a scalar joined to them, in the statements PuggleDB writes: to the server each quote
/// is a character of its own, so none may end a name or a string early.
@Suite("PostgreSQL quoting", .timeLimit(.minutes(1)))
struct PGQuotingTests {
    private typealias Server = PGServerReading

    /// A table with one key column and one more, both named as given.
    private static func details(_ ref: PGRelationRef, key: String, other: String) -> PGTableDetails {
        PGTableDetails(relation: PGRelation(ref: ref, kind: .table),
                       columns: [PGColumnInfo(name: key, position: 1, type: PGTestTypes.text, isNullable: false, isPrimaryKey: true),
                                 PGColumnInfo(name: other, position: 2, type: PGTestTypes.text)],
                       constraints: [PGConstraint(name: "key", kind: .primaryKey, columns: [key], definition: "PRIMARY KEY")])
    }

    // MARK: Names

    @Test("A table, schema, column or role named with a quote and a combining mark stays one name in every statement: catches a table's name that runs a UNION when its tab opens",
          arguments: PGJoiner.all)
    func names(joiner: PGJoiner) throws {
        let table = "x" + joiner("\"") + " WHERE false UNION SELECT 1 --"
        let schema = "s" + joiner("\"") + "\""
        let column = "c" + joiner("\"") + ", (SELECT 1) --"
        let ref = PGRelationRef(database: "shop", schema: schema, name: table)
        let query = PGTableQuery(relation: ref)
        for sql in [query.pageSQL(offset: 0, limit: 100), query.countSQL, query.selectSQL, "SELECT " + PGTransferNames.qualified(schema, table),
                    PGMaintenance.truncateSQL([ref], restartIdentity: true, cascade: false), PGMaintenance.vacuumSQL(ref, full: true, analyze: true),
                    PGMaintenance.reindexSQL(.relation(ref), concurrently: false), PGMaintenance.refreshSQL(ref, concurrently: false),
                    PGDDLWriter.comment(on: "TABLE " + ref.qualifiedName, "note").joined()] {
            #expect(Server.names(sql) == [Server.scalars(schema), Server.scalars(table)] && Server.statements(sql) == 1, "\(sql)")
        }
        #expect(Server.names(PGTransferNames.columnList([column, "id"])) == [Server.scalars(column)])
        #expect(Server.names(PGTableQuery(relation: ref, columns: ["id"]).pageSQL(offset: 0, limit: 10, identity: [column]))
            == [Server.scalars(column), Server.scalars(schema), Server.scalars(table)])
        let sorted = PGQueryBuilder(sort: [PGSortColumn(column: column, ascending: false)]).postgresOrderByClause()
        #expect(Server.names(sorted) == [Server.scalars(column)] && Server.names(PGQueryBuilder(columns: [PGSelectColumn(column: column)]).postgresSelectColumns().joined())
            == [Server.scalars(column)])
        for literals in [false, true] {
            let changes = PGRowChanges(updates: [PGRowChanges.RowKey(values: .byName(["id": "1"])): .byName([column: "v"])], inserts: [.byName(["id": "2", column: "w"])],
                                       deletes: [PGRowChanges.RowKey(values: .byName(["id": "3"]))])
            for statement in try PGRowChangeStatements(changes: changes, table: Self.details(ref, key: "id", other: column), literals: literals).statements() {
                let found = Server.names(statement.sql)
                #expect(found.count >= 2 && found.allSatisfy { [Server.scalars(schema), Server.scalars(table), Server.scalars(column)].contains($0) }, "\(statement.sql)")
                #expect(Server.statements(statement.sql) == 1, "\(statement.sql)")
            }
        }
        let role = PGRole(name: table, canLogin: true, memberOf: [column])
        for sql in PGRoles.createSQL(role, password: nil) + [PGRoles.dropSQL(table)] {
            #expect(Server.names(sql).allSatisfy { [Server.scalars(table), Server.scalars(column)].contains($0) } && Server.statements(sql) == 1, "\(sql)")
        }
        let copied = PGRowsText.text(columns: [PGColumn(name: column, typeOID: PGTypeOID.int4, typeName: "integer")], rows: [["1"]], format: .sqlInsert, table: ref)
        #expect(Server.names(copied) == [Server.scalars(schema), Server.scalars(table), Server.scalars(column)] && Server.statements(copied) == 1, "\(copied)")
    }

    @Test("A name is read back as itself from SQL, whatever its quotes or its ends join: catches a column taken for another", arguments: PGJoiner.all)
    func readsNames(joiner: PGJoiner) throws {
        for name in ["x" + joiner("\"") + "y", joiner("\""), joiner("") + "x", "x" + joiner(""), joiner("") + "\"", "\"" + joiner("\"") + "\"", "Plain Name"] {
            let quoted = PostgresSQL.quoteIdentifier(name)
            let source = PGSource(quoted)
            let token = try #require(source.tokens.first)
            #expect(source.tokens.count == 1 && source.name(token).map(Server.scalars) == Server.scalars(name), "\(quoted)")
            // An ORDER BY’s and a SELECT list’s column, and one whose closing quote isn’t typed yet.
            let sort = PGQueryBuilder().postgresReading(whereClause: "", orderBy: quoted + " DESC").sort
            #expect(sort.count == 1 && sort.first.map { Server.scalars($0.column) } == Server.scalars(name) && sort.first?.isExpression == false, "\(quoted)")
            #expect(Server.scalars(PGTableQuerySQL.columnName(quoted)) == Server.scalars(name), "\(quoted)")
        }
        let open = PGSource("\"a\"\"" + joiner("") + "b")
        #expect(open.tokens.first.flatMap { open.name($0) }.map(Server.scalars) == Server.scalars("a\"" + joiner("") + "b"))
        let unicode = PGSource("U&\"" + joiner("") + "b\"")
        #expect(unicode.tokens.first.flatMap { unicode.name($0) }.map(Server.scalars) == Server.scalars(joiner("") + "b"))
    }

    @Test("A character that only looks like a mark stays itself in names and values: catches a name quoted as another's")
    func lookalikes() {
        // U+037E is canonically a semicolon, U+1FEF a backtick, U+212A a K.
        for name in ["a\u{37E}b", "a\u{1FEF}b", "\u{212A}", "e\u{301}", "\u{E9}"] {
            #expect(Server.scalars(PostgresSQL.quoteIdentifier(name)) == Server.scalars("\"" + name + "\""))
            #expect(Server.scalars(PGValues.literal(name)) == Server.scalars("'" + name + "'"))
        }
    }

    @Test("A name completed inside an open quote comes with its own quotes doubled: catches a completed name that ends the quoting", arguments: PGJoiner.all)
    func completedName(joiner: PGJoiner) {
        let name = "x" + joiner("\"") + "y"
        var catalog = PostgresSQL.CompletionCatalog(schemas: ["public", name], relations: [PGRelation(ref: PGRelationRef(database: "shop", schema: "public", name: name), kind: .table)])
        catalog.columns = [PGRelationRef(database: "shop", schema: "public", name: name): [PGColumnInfo(name: name, position: 1, type: PGTestTypes.text)]]
        let doubled = Server.scalars(ScalarText.doubling("\"", in: name))
        for sql in ["SELECT * FROM \"x", "SELECT * FROM public.\"x", "SELECT \"x"] {
            let script = sql == "SELECT \"x" ? sql + "\" FROM \"" + ScalarText.doubling("\"", in: name) + "\"" : sql
            let items = PostgresSQL.completions(in: script, cursor: sql.utf16.count, catalog: catalog).completions.items
            #expect(!items.isEmpty && items.allSatisfy { Server.scalars($0.text) == doubled }, "\(sql): \(items.map(\.text))")
        }
        // Typed as far as its own quote, doubled as it must be.
        let typed = "SELECT * FROM \"x" + joiner.before + "\"\"" + joiner.after
        let items = PostgresSQL.completions(in: typed, cursor: typed.utf16.count, catalog: catalog).completions.items
        #expect(items.contains { Server.scalars($0.text) == doubled }, "\(items.map(\.text))")
    }

    // MARK: Values

    @Test("A value with a quote and a combining mark stays one string in every statement: catches a value that ends its string and runs the rest", arguments: PGJoiner.all)
    func values(joiner: PGJoiner) throws {
        let ref = PGRelationRef(database: "shop", schema: "public", name: "t")
        for value in ["x" + joiner("'") + "); DROP TABLE t; --", joiner("'"), "it's" + joiner(""), "'" + joiner("'") + "''", joiner("") + "x", "a\\" + joiner("'")] {
            let expected = Server.scalars(value)
            for literal in [PGValues.literal(value), PGClientConnection.literal(value), PGValues.typedLiteral(value, typeName: ""),
                            PGLiterals.value(value, oid: PGTypeOID.text, typeName: "text")] {
                #expect(Server.strings(literal) == [expected] && Server.statements("SELECT " + literal) == 1, "\(literal)")
            }
            let typed = PGValues.typedLiteral(value, typeName: "public.mood")
            #expect(Server.strings(typed) == [expected] && Server.statements("SELECT " + typed) == 1, "\(typed)")
            for sql in PGDDLWriter.comment(on: "TABLE t", value) + [PGRoles.createSQL(PGRole(name: "r", comment: value), password: nil).last ?? ""] {
                #expect(Server.strings(sql) == [expected] && Server.statements(sql) == 1, "\(sql)")
            }
            let copied = PGRowsText.text(columns: [PGColumn(name: "v", typeOID: PGTypeOID.text, typeName: "text")], rows: [[value]], format: .sqlInsert, table: ref)
            let exported = PGExportPreview.text(columns: [PGColumn(name: "v", typeOID: PGTypeOID.text, typeName: "text")], rows: [[value]],
                                                format: .sqlInserts(table: ref, rowsPerStatement: 1))
            for sql in [copied, exported] { #expect(Server.strings(sql) == [expected] && Server.statements(sql) == 1, "\(sql)") }
            let changes = PGRowChanges(updates: [PGRowChanges.RowKey(values: .byName(["a": value])): .byName(["b": value])])
            let preview = try changes.previewSQL(for: Self.details(ref, key: "a", other: "b"))
            #expect(Server.strings(preview) == [expected, expected] && Server.statements(preview) == 3, "\(preview)")
        }
    }

    // MARK: Parameters

    @Test("A parameter’s name may start with a mark, after its quote: catches a :\"name\" sent as it's written", arguments: PGJoiner.all)
    func parameters(joiner: PGJoiner) {
        let name = joiner("") + "c"
        let sql = "SELECT :\"" + name + "\", :'" + name + "v' FROM t"
        #expect(PostgresSQL.parameters(in: sql).named.map(Server.scalars) == [Server.scalars(name), Server.scalars(name + "v")])
        let numbered = PostgresSQL.numberingNamedParameters(sql)
        #expect(numbered.names.map(Server.scalars) == [Server.scalars(name + "v")] && numbered.sql.hasSuffix(", $1 FROM t"), "\(numbered.sql)")
        let substituted = PostgresSQL.substitutingIdentifierParameters(sql, values: [name: "Order Lines"])
        #expect(Server.names(substituted) == [Server.scalars("Order Lines")], "\(substituted)")
        let prepared = PostgresDialect().prepare(sql, values: [":\"" + name + "\"": "Order Lines", ":" + name + "v": "1"])
        #expect(Server.names(prepared.sql) == [Server.scalars("Order Lines")] && prepared.parameters.map(\.value) == ["1"], "\(prepared.sql)")
    }
}
