import Foundation
import Testing
@testable import PuggleDBKit

/// Filters whose quotes, backslashes, wildcards or comments have a scalar joined to them, written by the query builder and
/// read back from the filter bar a scalar at a time, as the server reads them.
@Suite("PostgreSQL query quoting", .timeLimit(.minutes(1)))
struct PGQueryQuotingTests {
    private typealias Server = PGServerReading

    private static func written(_ condition: PGCondition) -> String {
        PGQueryBuilder(root: PGConditionGroup(items: [.condition(condition)])).whereClause(types: PGTestTypes.orders)
    }

    private static func read(_ text: String) -> PGCondition? {
        PGQueryBuilder().postgresReading(whereClause: text, orderBy: "").root.items.first?.condition
    }

    private static func query(where whereClause: String, orderBy: String = "") -> PGTableQuery {
        PGTableQuery(relation: PGRelationRef(database: "shop", schema: "public", name: "t"), whereClause: whereClause, orderBy: orderBy)
    }

    // MARK: Values

    @Test("A value with a quote or a backslash a mark joins, or a mark at its ends, reads back as itself from the filter bar: catches a filter’s value taken for SQL, or read as another",
          arguments: PGJoiner.all)
    func values(joiner: PGJoiner) {
        for value in ["x" + joiner("'") + ") OR true --", joiner("'"), joiner("") + "x", "x" + joiner(""), "a" + joiner("\\") + "b", "'" + joiner("'"), joiner("")] {
            for op: PGConditionOperator in [.equals, .notEquals, .less, .isIn, .between, .like, .iLike, .matchesRegex, .contains, .startsWith, .endsWith] {
                let values = op == .between ? [value, value] : [value]
                let text = Self.written(PGCondition(column: "status", op: op, values: values))
                #expect(Server.statements("SELECT " + text) == 1 && Server.strings(text).count == values.count, "\(text)")
                let row = Self.read(text)
                #expect(row?.op == op && row?.values.map(Server.scalars) == values.map(Server.scalars) && row?.valuesAreExpressions == false, "\(text)")
            }
        }
    }

    @Test("LIKE’s wildcards and backslashes are themselves in a value, whatever joins them: catches “50%” and a mark finding 5000", arguments: PGJoiner.all)
    func wildcards(joiner: PGJoiner) {
        /// A mark of a pattern escaped, with the scalar beside it.
        func escaped(_ mark: String) -> String { joiner.before + "\\" + mark + joiner.after }
        let (percent, underscore, backslash) = (joiner("%"), joiner("_"), joiner("\\"))
        for (value, pattern) in [("50" + percent, "%50" + escaped("%") + "%"), ("a" + underscore + "b", "%a" + escaped("_") + "b%"), (backslash, "%" + escaped("\\") + "%"),
                                 (percent + underscore + backslash, "%" + escaped("%") + escaped("_") + escaped("\\") + "%")] {
            let text = Self.written(PGCondition(column: "note", op: .contains, values: [value]))
            #expect(Server.strings(text) == [Server.scalars(pattern)], "\(text)")
            let row = Self.read(text)
            #expect(row?.op == .contains && row?.values.map(Server.scalars) == [Server.scalars(value)], "\(text)")
        }
        // A pattern typed with a wildcard beside such a scalar is a LIKE, its wildcard kept.
        let typed = Self.read("note LIKE 'a" + percent + "b'")
        #expect(typed?.op == .like && typed?.values.map(Server.scalars) == [Server.scalars("a" + percent + "b")])
        let ends = Self.read("note LIKE '%" + joiner("") + "b'")
        #expect(ends?.op == .endsWith && ends?.values.map(Server.scalars) == [Server.scalars(joiner("") + "b")])
        let starts = Self.read("note LIKE 'b" + joiner("") + "%'")
        #expect(starts?.op == .startsWith && starts?.values.map(Server.scalars) == [Server.scalars("b" + joiner(""))])
    }

    @Test("Strings with backslash escapes and dollar quotes are read past the marks joined to their quotes and escapes: catches a value cut, or read as SQL", arguments: PGJoiner.all)
    func strings(joiner: PGJoiner) {
        let mark = joiner("")
        let cases: [(written: String, value: String)] = [
            ("E'" + mark + "a'", mark + "a"), ("E'a\\\\" + mark + "b'", "a\\" + mark + "b"), ("E'it\\'" + mark + "s'", "it'" + mark + "s"),
            ("E'it''" + mark + "s'", "it'" + mark + "s"), ("E'a\\n" + mark + "b'", "a\n" + mark + "b"), ("E'\\x41" + mark + "'", "A" + mark),
            ("E'\\101" + mark + "'", "A" + mark), ("E'\\u0041" + mark + "'", "A" + mark), ("e'x" + mark + "'", "x" + mark), ("N'" + mark + "x'", mark + "x"),
            ("'x''" + mark + "'", "x'" + mark), ("$$" + mark + "x" + mark + "$$", mark + "x" + mark), ("$tag$" + mark + "it's$tag$", mark + "it's"),
            ("$" + mark + "t$x" + mark + "$" + mark + "t$", "x" + mark),
        ]
        for (written, value) in cases {
            let row = Self.read("note = " + written)
            #expect(row?.op == .equals && row?.values.map(Server.scalars) == [Server.scalars(value)] && row?.valuesAreExpressions == false, "\(written)")
        }
    }

    @Test("Array elements are read into an array's text, each quoted as the server needs it whatever joins its marks: catches an element split in two", arguments: PGJoiner.all)
    func arrays(joiner: PGJoiner) throws {
        let elements = ["a" + joiner("\"") + "b", "c" + joiner("{") + "d", "e" + joiner(",") + "f", joiner("\\"), joiner(" ") + "g", joiner("}"), "NULL", "", "plain", joiner("")]
        let row = try #require(Self.read("tags @> ARRAY[" + elements.map { "'" + $0 + "'" }.joined(separator: ", ") + "]::text[]"))
        let text = try #require(row.values.first)
        let read = PGValues.arrayElements(text)?.map { Server.scalars($0 ?? "\u{0}") }
        #expect(row.op == .containsValue && row.valuesAreExpressions == false && read == elements.map(Server.scalars), "\(text)")
        #expect(Server.strings(Self.written(row)) == [Server.scalars(text)], "\(Self.written(row))")
        // An array typed as one stays one, also when its brace joins what follows it.
        let typed = Self.written(PGCondition(column: "tags", op: .containsValue, values: [joiner("{") + "a}"]))
        #expect(typed.contains("ARRAY[") == !joiner.before.isEmpty && Server.strings(typed) == [Server.scalars(joiner("{") + "a}")], "\(typed)")
    }

    // MARK: Casts, clauses and layout

    @Test("A type's name keeps its quotes, and what's in them, in a cast: catches a name whose quote a mark joins losing its end", arguments: PGJoiner.all)
    func castNames(joiner: PGJoiner) {
        for name in ["a" + joiner("\"") + "(b)", joiner("\"") + "(", "x" + joiner("") + ")", joiner("") + "\"[]"] {
            let type = "public.\"" + ScalarText.doubling("\"", in: name) + "\""
            #expect(Server.scalars(PGCastTypes.castName(type)) == Server.scalars(type), "\(type)")
            #expect(Server.scalars(PGCastTypes.castName(type + "(10,2)[]")) == Server.scalars(type + "[]"), "\(type)")
        }
    }

    @Test("An unclosed quote is marked where it starts, inside the text, whatever joins it: catches a mark past the filter bar's end", arguments: PGJoiner.all)
    func problems(joiner: PGJoiner) {
        for (opening, length) in [("'", 1), ("E'", 2), ("\"", 1), ("U&\"", 3), ("$$", 2), ("$t$", 3)] {
            let text = "a = " + opening + joiner("") + "b"
            let problem = Self.query(where: text).problems().whereProblem
            #expect(problem?.1 == NSRange(location: 4, length: length), "\(text): \(String(describing: problem))")
        }
        let tagged = Self.query(where: "a = $" + joiner("") + "t$b").problems().whereProblem
        #expect(tagged.map { Server.scalars($0.0) } == Server.scalars("This dollar-quoted string isn't closed: it needs $" + joiner("") + "t$ at its end."))
        #expect(tagged?.1 == NSRange(location: 4, length: 3 + joiner("").utf16.count))
    }

    @Test("A clause that ends in a -- comment ends its line, whatever joins the dashes: catches a LIMIT swallowed by the comment, and every row read", arguments: PGJoiner.all)
    func comments(joiner: PGJoiner) {
        let mark = joiner("")
        let sql = Self.query(where: "a = 1 --" + mark + " note", orderBy: "id --" + mark).pageSQL(offset: 0, limit: 10)
        #expect(Server.scalars(sql) == Server.scalars("SELECT * FROM public.t WHERE a = 1 --" + mark + " note\nORDER BY id --" + mark + "\n LIMIT 10 OFFSET 0"), "\(sql)")
        let plain = PostgresSQL.format("select a --x note\nfrom t where b = 1")
        let marked = PostgresSQL.format("select a --" + mark + " note\nfrom t where b = 1")
        #expect(Server.scalars(marked) == Server.scalars(plain.replacingOccurrences(of: "--x", with: "--" + mark)), "\(marked)")
    }
}
