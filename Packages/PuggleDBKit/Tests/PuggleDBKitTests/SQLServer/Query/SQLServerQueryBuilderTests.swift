import Foundation
import Testing
@testable import PuggleDBKit

/// The visual query builder’s rows written as T-SQL, and hand-written T-SQL read back into rows.
@Suite("SQL Server query builder", .timeLimit(.minutes(1)))
struct SQLServerQueryBuilderTests {
    private let dialect = SQLServerDialect(server: nil)
    private let types: [String: RelationalColumnType] = [
        "id": SQLServerQueryTypes.int, "name": SQLServerQueryTypes.nvarchar, "code": SQLServerQueryTypes.varchar, "total": SQLServerQueryTypes.decimal,
        "active": SQLServerQueryTypes.bit, "created": SQLServerQueryTypes.datetime2, "data": SQLServerQueryTypes.varbinary,
        "price": SQLServerQueryTypes.money, "doc": SQLServerQueryTypes.nvarcharMax,
    ]

    private func written(_ conditions: RelationalCondition..., match: RelationalConditionGroup.Match = .all) -> String {
        dialect.whereClause(RelationalConditionGroup(match: match, items: conditions.map(RelationalConditionItem.condition)), types: types)
    }

    private func read(_ text: String) -> [RelationalCondition] {
        dialect.readConditions(text).items.compactMap(\.condition)
    }

    // MARK: Writing

    @Test("Values are literals of their column’s kind: numbers, bit and binary bare, ASCII varchar plain, the rest N'…': catches varchar indexes lost to N'…' and bit compared with text")
    func literals() {
        #expect(written(RelationalCondition(column: "id", op: .equals, values: ["5"])) == "id = 5")
        #expect(written(RelationalCondition(column: "name", values: ["it's"])) == "name = N'it''s'")
        #expect(written(RelationalCondition(column: "code", values: ["AB-1"])) == "code = 'AB-1'")
        #expect(written(RelationalCondition(column: "code", values: ["é"])) == "code = N'é'")
        #expect(written(RelationalCondition(column: "active", values: ["true"])) == "active = 1")
        #expect(written(RelationalCondition(column: "data", values: ["0x0A0B"])) == "data = 0x0A0B")
        #expect(written(RelationalCondition(column: "total", op: .greater, values: ["abc"])) == "total > N'abc'")
        #expect(written(RelationalCondition(column: "unknown", values: ["5"])) == "unknown = N'5'")
        #expect(written(RelationalCondition(column: "created", op: .less, values: ["DATEADD(day, -7, SYSDATETIME())"], valuesAreExpressions: true))
            == "created < DATEADD(day, -7, SYSDATETIME())")
    }

    @Test("Names go in brackets only when T-SQL needs them: catches a reserved word or a space read as SQL")
    func names() {
        #expect(written(RelationalCondition(column: "order", values: ["1"])) == "[order] = N'1'")
        #expect(written(RelationalCondition(column: "Order Lines", values: ["1"])) == "[Order Lines] = N'1'")
        #expect(written(RelationalCondition(column: "a]b", values: ["1"])) == "[a]]b] = N'1'")
        #expect(written(RelationalCondition(column: "2nd", values: ["1"])) == "[2nd] = N'1'")
        #expect(written(RelationalCondition(column: "Größe", values: ["1"])) == "[Größe] = N'1'")
    }

    @Test("Contains and its kin put %, _ and [ in brackets, and read a column that isn’t text as text: catches 50% matching 5000 and LIKE on a date’s month names")
    func textOperators() {
        #expect(written(RelationalCondition(column: "name", op: .contains, values: ["50%_[x"])) == "name LIKE N'%50[%][_][[]x%'")
        #expect(written(RelationalCondition(column: "name", op: .startsWith, values: ["A"])) == "name LIKE N'A%'")
        #expect(written(RelationalCondition(column: "name", op: .endsWith, values: ["z"])) == "name LIKE N'%z'")
        #expect(written(RelationalCondition(column: "created", op: .contains, values: ["2024-05"])) == "CONVERT(nvarchar(max), created, 121) LIKE N'%2024-05%'")
        #expect(written(RelationalCondition(column: "price", op: .like, values: ["%.50"])) == "CONVERT(nvarchar(max), price, 2) LIKE N'%.50'")
        #expect(written(RelationalCondition(column: "id", op: .contains, values: ["7"])) == "CONVERT(nvarchar(max), id) LIKE N'%7%'")
        #expect(written(RelationalCondition(column: "name", op: .startsWith, values: ["@prefix"], valuesAreExpressions: true))
            == "name LIKE CONCAT(@prefix, N'%')")
        #expect(written(RelationalCondition(column: "name", op: .iLike, values: ["a%"])) == "LOWER(name) LIKE LOWER(N'a%')")
    }

    @Test("Operators T-SQL lacks are written its way: IS TRUE as = 1, regular expressions with REGEXP_LIKE, keys with JSON_PATH_EXISTS: catches IS TRUE sent to SQL Server")
    func tsqlForms() {
        #expect(written(RelationalCondition(column: "active", op: .isTrue)) == "active = 1")
        #expect(written(RelationalCondition(column: "active", op: .isFalse)) == "active = 0")
        #expect(written(RelationalCondition(column: "name", op: .matchesRegex, values: ["^A.*z$"])) == "REGEXP_LIKE(name, N'^A.*z$')")
        #expect(written(RelationalCondition(column: "name", op: .matchesRegexIgnoringCase, values: ["^a"])) == "REGEXP_LIKE(name, N'^a', 'i')")
        #expect(written(RelationalCondition(column: "doc", op: .hasKey, values: ["name"])) == "JSON_PATH_EXISTS(doc, N'$.name') = 1")
        #expect(written(RelationalCondition(column: "doc", op: .hasKey, values: ["first \"name\""])) == "JSON_PATH_EXISTS(doc, N'$.\"first \\\"name\\\"\"') = 1")
        #expect(written(RelationalCondition(column: "doc", op: .containsValue, values: ["1"])) == "")
        #expect(written(RelationalCondition(column: "id", op: .isIn, values: ["1", "2"]), RelationalCondition(column: "total", op: .notBetween, values: ["1", "9"]))
            == "id IN (1, 2) AND total NOT BETWEEN 1 AND 9")
    }

    @Test("Groups go in parentheses, a none group as NOT (… OR …), and custom SQL with its own OR in parentheses: catches a NOT that binds to one row only")
    func groups() {
        let any = RelationalConditionGroup(match: .any, items: [.condition(RelationalCondition(column: "id", values: ["1"])),
                                                                .condition(RelationalCondition(column: "id", values: ["2"]))])
        let none = RelationalConditionGroup(match: .none, items: any.items)
        let custom = RelationalCondition(op: .custom, values: ["a = 1 OR b = 2"])
        let root = RelationalConditionGroup(items: [.group(any), .group(none), .condition(custom)])
        #expect(dialect.whereClause(root, types: types) == "(id = 1 OR id = 2) AND NOT (id = 1 OR id = 2) AND (a = 1 OR b = 2)")
        let switchedOff = RelationalConditionGroup(items: [.condition(RelationalCondition(column: "id", values: ["1"], isEnabled: false))])
        #expect(dialect.whereClause(switchedOff, types: types) == "")
    }

    @Test("NULLs go where the sort asks with a CASE key SQL Server reads, since T-SQL has no NULLS FIRST: catches NULLS LAST sent to SQL Server")
    func sorting() {
        #expect(dialect.orderByClause([RelationalSortColumn(column: "name", ascending: false), RelationalSortColumn(column: "order")]) == "name DESC, [order]")
        #expect(dialect.orderByClause([RelationalSortColumn(column: "name", nullsFirst: false)]) == "CASE WHEN name IS NULL THEN 1 ELSE 0 END, name")
        #expect(dialect.orderByClause([RelationalSortColumn(column: "total", ascending: false, nullsFirst: true)])
            == "CASE WHEN total IS NULL THEN 0 ELSE 1 END, total DESC")
        #expect(dialect.orderByClause([RelationalSortColumn(column: "name", nullsFirst: true)]) == "name")
        #expect(dialect.orderByClause([RelationalSortColumn(column: "LEN(name)", isExpression: true), RelationalSortColumn(column: "")]) == "LEN(name)")
        #expect(dialect.selectList([RelationalSelectColumn(column: "name"), RelationalSelectColumn(column: "name"), RelationalSelectColumn(column: "key")])
            == ["name", "[key]"])
    }

    @Test("Operators follow the server: regular expressions on 2025 and Azure SQL Database, has key from 2022: catches a REGEXP_LIKE offered to SQL Server 2019")
    func operatorsByVersion() {
        let old = SQLServerDialect(server: SQLServerServerInfo(majorVersion: 15)).conditionOperators
        let current = SQLServerDialect(server: SQLServerServerInfo(majorVersion: 16)).conditionOperators
        let newest = SQLServerDialect(server: SQLServerServerInfo(majorVersion: 17)).conditionOperators
        let azure = SQLServerDialect(server: SQLServerServerInfo(majorVersion: 12, engineEdition: .sqlDatabase)).conditionOperators
        #expect(!old.contains(.matchesRegex) && !old.contains(.hasKey) && old.contains(.contains) && old.last == .custom)
        #expect(current.contains(.hasKey) && !current.contains(.matchesRegex))
        #expect(newest.contains(.matchesRegex) && newest.contains(.matchesRegexIgnoringCase) && newest.contains(.hasKey))
        #expect(azure.contains(.matchesRegex) && azure.contains(.hasKey))
        #expect(![RelationalConditionOperator.iLike, .notILike, .containsValue].contains(where: newest.contains))
    }

    // MARK: Reading

    @Test("Comparisons read either way round, with T-SQL’s !< and !>, and names bare, in brackets or in double quotes: catches 5 < total read as total < 5")
    func readComparisons() {
        let rows = read("WHERE status = N'shipped' AND 5 < total AND [Order Lines] <> 'x' AND \"name\" != N'it''s' AND x !< 3 AND id = -5")
        #expect(rows.map(\.column) == ["status", "total", "Order Lines", "name", "x", "id"])
        #expect(rows.map(\.op) == [.equals, .greater, .notEquals, .notEquals, .greaterOrEqual, .equals])
        #expect(rows.map(\.values) == [["shipped"], ["5"], ["x"], ["it's"], ["3"], ["-5"]])
        #expect(rows.allSatisfy { !$0.valuesAreExpressions })
    }

    @Test("LIKE patterns of one text between % are contains, starts with and ends with, minding brackets and ESCAPE: catches [%] read as a wildcard")
    func readLike() {
        let rows = read("""
            name LIKE N'%abc%' AND name LIKE 'abc%' AND name LIKE '%abc' AND name LIKE 'a%c' AND name LIKE N'%50[%]%' \
            AND name LIKE N'%50!%%' ESCAPE N'!' AND name LIKE '[a-c]%' AND name NOT LIKE '%x%'
            """)
        #expect(rows.map(\.op) == [.contains, .startsWith, .endsWith, .like, .contains, .contains, .like, .notLike])
        #expect(rows.map(\.values) == [["abc"], ["abc"], ["abc"], ["a%c"], ["50%"], ["50%"], ["[a-c]%"], ["%x%"]])
    }

    @Test("A column the writer read as text reads back as itself, and CONCAT patterns as expressions: catches a CONVERT round trip turning into custom SQL")
    func readConversions() {
        let rows = read("CONVERT(nvarchar(max), created, 121) LIKE N'%2024%' AND CAST(id AS nvarchar(max)) LIKE N'7%' AND name LIKE CONCAT(N'%', @x, N'%')")
        #expect(rows.map(\.column) == ["created", "id", "name"])
        #expect(rows.map(\.op) == [.contains, .startsWith, .contains])
        #expect(rows[2].values == ["@x"] && rows[2].valuesAreExpressions)
        // Converted columns compared any other way stay as written.
        #expect(read("CONVERT(nvarchar(max), created, 121) = N'x'").first?.op == .custom)
    }

    @Test("IN, BETWEEN, IS NULL, REGEXP_LIKE and JSON_PATH_EXISTS read as their rows; subqueries and qualified names stay custom: catches BETWEEN’s AND splitting the condition")
    func readOthers() {
        let rows = read("""
            id IN (1, 2) AND total BETWEEN 1 AND 5 AND deleted IS NULL AND kept IS NOT NULL AND REGEXP_LIKE(name, N'^A', 'i') \
            AND JSON_PATH_EXISTS(doc, N'$."first name"') = 1 AND id NOT IN (SELECT id FROM t) AND t.id = 5
            """)
        #expect(rows.map(\.op) == [.isIn, .between, .isNull, .isNotNull, .matchesRegexIgnoringCase, .hasKey, .custom, .custom])
        #expect(rows[0].values == ["1", "2"] && rows[1].values == ["1", "5"] && rows[5].values == ["first name"])
        #expect(rows[6].values == ["id NOT IN (SELECT id FROM t)"] && rows[7].values == ["t.id = 5"])
    }

    @Test("A value written as pieces joined on, as a backslash before a line break or a NUL is, reads back as the one value it is: catches a filter’s row that turns into SQL as written once the builder writes it")
    func readJoinedLiterals() {
        let long = String(repeating: "x", count: 3_000) + "\\\n" + String(repeating: "y", count: 3_000)
        for value in ["C:\\dir\\\nnext", "a\\\r\nb", "a\\\rb", "a\u{0}b", long] {
            for column in ["name", "code"] {
                for op in [RelationalConditionOperator.equals, .notEquals, .contains, .startsWith, .endsWith] {
                    var builder = RelationalQueryBuilder()
                    builder.add(RelationalCondition(column: column, op: op, values: [value]))
                    let text = builder.whereClause(using: dialect, types: types)
                    #expect(text.contains(" + "), "\(column) \(op): \(text.prefix(80).debugDescription)")
                    let back = read(text)
                    #expect(back.map(\.op) == [op] && back.first?.values == [value] && back.first?.valuesAreExpressions == false,
                            "\(column) \(op): \(text.prefix(80).debugDescription)")
                    #expect(dialect.reading(builder, whereClause: text, orderBy: "") == builder, "\(column) \(op)")
                }
            }
            let list = read(written(RelationalCondition(column: "name", op: .isIn, values: [value, "plain"])))
            #expect(list.first?.values == [value, "plain"] && list.first?.valuesAreExpressions == false)
        }
        // Joined text the server cuts at 4,000 characters, without a max type first, stays as written.
        let cut = read("name = N'" + String(repeating: "x", count: 3_000) + "' + N'" + String(repeating: "y", count: 3_000) + "'")
        #expect(cut.first?.valuesAreExpressions == true)
        #expect(read("name = N'a' + LOWER(N'B')").first?.valuesAreExpressions == true && read("name = N'a' + NCHAR(233)").first?.valuesAreExpressions == true)
        // A backslash before a line break inside one literal goes with the line break, as the server reads it.
        #expect(read("name = N'C:\\dir\\\nnext'").first?.values == ["C:\\dirnext"] && read("name = 'a\\\r\nb'").first?.values == ["ab"])
    }

    @Test("Values that aren’t literals stay as written: catches a money literal or a function call turned into text")
    func readExpressions() {
        let rows = read("price = $5 AND created > DATEADD(day, -7, GETDATE()) AND flag = TRUE AND data = 0x0A")
        #expect(rows.map(\.values) == [["$5"], ["DATEADD(day, -7, GETDATE())"], ["TRUE"], ["0x0A"]])
        #expect(rows.map(\.valuesAreExpressions) == [true, true, true, false])
    }

    @Test("AND binds before OR, and NOT (…) is a none group: catches a OR b AND c read as (a OR b) AND c")
    func readGroups() {
        let root = dialect.readConditions("a = 1 OR b = 2 AND c = 3")
        #expect(root.match == .any && root.items.count == 2)
        #expect(root.items[1].group?.match == .all && root.items[1].group?.items.count == 2)
        let none = dialect.readConditions("NOT (a = 1 OR b = 2)")
        #expect(none.items.first?.group?.match == RelationalConditionGroup.Match.none && none.items.first?.group?.items.count == 2)
    }

    @Test("ORDER BY reads columns, directions and expressions, and a CASE … IS NULL key as its column’s NULLs: catches the writer’s NULLs key read back as a second sort")
    func readSort() {
        let sort = dialect.readSort("ORDER BY name DESC, [total], LEN(name) ASC, CASE WHEN code IS NULL THEN 1 ELSE 0 END, code DESC")
        #expect(sort.map(\.column) == ["name", "total", "LEN(name)", "code"])
        #expect(sort.map(\.ascending) == [false, true, true, false])
        #expect(sort.map(\.isExpression) == [false, false, true, false])
        #expect(sort[3].nullsFirst == false)
        let unpaired = dialect.readSort("CASE WHEN code IS NULL THEN 1 ELSE 0 END, name")
        #expect(unpaired.count == 2 && unpaired[0].isExpression)
    }

    @Test("Two columns whose names differ only in how an accent is written, which a binary collation keeps apart, are each sorted by and shown, each once, and a NULLs key reads as its own column's alone: catches ⇧-clicking the second one's header sorting by the first alone")
    func accentTwinSorts() {
        let composed = "Caf\u{E9}", decomposed = "Cafe\u{301}"
        func bytes(_ texts: [String]) -> [[UInt8]] { texts.map { Array($0.utf8) } }
        let one = dialect.orderByClause([RelationalSortColumn(column: composed)])
        let other = dialect.orderByClause([RelationalSortColumn(column: decomposed, ascending: false)])
        let both = dialect.orderByClause([RelationalSortColumn(column: composed), RelationalSortColumn(column: decomposed, ascending: false),
                                          RelationalSortColumn(column: composed)])
        #expect(bytes([both]) == bytes([one + ", " + other]))
        let read = dialect.readSort(both)
        #expect(bytes(read.map(\.column)) == bytes([composed, decomposed]) && read.map(\.ascending) == [true, false])
        #expect(bytes(dialect.selectList([RelationalSelectColumn(column: composed), RelationalSelectColumn(column: decomposed),
                                          RelationalSelectColumn(column: composed)]))
            == bytes(dialect.selectList([RelationalSelectColumn(column: composed)]) + dialect.selectList([RelationalSelectColumn(column: decomposed)])))
        let keyed = dialect.readSort(dialect.orderByClause([RelationalSortColumn(column: composed, nullsFirst: false)]))
        #expect(keyed.count == 1 && keyed.first?.nullsFirst == false && bytes(keyed.map(\.column)) == bytes([composed]))
        let keyOfOne = dialect.readSort("CASE WHEN \(one) IS NULL THEN 1 ELSE 0 END, \(dialect.orderByClause([RelationalSortColumn(column: decomposed)]))")
        #expect(keyOfOne.count == 2 && keyOfOne.first?.isExpression == true && bytes([keyOfOne.last?.column ?? ""]) == bytes([decomposed])
            && keyOfOne.last?.nullsFirst == nil)
    }

    // MARK: Round trips

    @Test("Writing the builder and reading the text back gives the same builder, IDs and all: catches rows replaced as the filter bar follows the builder")
    func roundTrip() {
        var builder = RelationalQueryBuilder()
        builder.add(RelationalCondition(column: "name", op: .contains, values: ["50%"]))
        builder.add(RelationalCondition(column: "active", op: .isTrue))
        builder.add(RelationalCondition(column: "total", op: .between, values: ["1", "9"]))
        builder.add(RelationalCondition(column: "created", op: .startsWith, values: ["2024"]))
        builder.add(RelationalCondition(column: "id", op: .isIn, values: ["1", "2"]))
        builder.add(RelationalCondition(column: "skipped", values: ["x"], isEnabled: false))
        builder.addGroup(.none, conditions: [RelationalCondition(column: "code", values: ["A"]), RelationalCondition(column: "code", values: ["B"])])
        builder.sortBy("name", ascending: false)
        builder.sort.append(RelationalSortColumn(column: "code", nullsFirst: false))
        let whereText = builder.whereClause(using: dialect, types: types)
        let orderText = builder.orderByClause(using: dialect)
        #expect(whereText == "name LIKE N'%50[%]%' AND active = 1 AND total BETWEEN 1 AND 9 AND CONVERT(nvarchar(max), created, 121) LIKE N'2024%' "
            + "AND id IN (1, 2) AND NOT (code = 'A' OR code = 'B')")
        #expect(dialect.reading(builder, whereClause: whereText, orderBy: orderText) == builder)
    }

    @Test("Text that changed replaces only the rows it changed, keeping their IDs: catches the whole builder rebuilt on every keystroke")
    func readingChanges() {
        var builder = RelationalQueryBuilder()
        builder.add(RelationalCondition(column: "id", values: ["1"]))
        builder.add(RelationalCondition(column: "name", op: .startsWith, values: ["A"]))
        let read = dialect.reading(builder, whereClause: "id = 1 AND name LIKE N'B%'", orderBy: "")
        #expect(read.root.items.count == 2 && read.root.items[0] == builder.root.items[0])
        #expect(read.root.items[1].id == builder.root.items[1].id && read.root.items[1].condition?.values == ["B"])
    }

    // MARK: Joined marks

    @Test("A value whose quote, wildcard, bracket or escape is joined to another character is one string to the server and reads back as it was: catches a filter’s value that runs as SQL or matches other rows")
    func joinedMarks() {
        typealias Marks = SQLServerJoinedMarks
        for mark in ["'", "%", "_", "[", "]", "\\", "\""] {
            for value in Marks.texts(with: mark) {
                for op in [RelationalConditionOperator.equals, .contains, .startsWith, .endsWith] {
                    let text = written(RelationalCondition(column: "name", op: op, values: [value]))
                    guard let seen = Marks.serverReads(String(text.unicodeScalars.dropFirst(op == .equals ? "name = ".count : "name LIKE ".count))) else {
                        Issue.record("\(op) \(Marks.scalars(value) ?? []) isn’t one string")
                        continue
                    }
                    if op == .equals {
                        #expect(Marks.scalars(seen) == Marks.scalars(value), "\(Marks.scalars(value) ?? [])")
                    } else {
                        let pattern = Array(seen.unicodeScalars).dropFirst(op == .startsWith ? 0 : 1).dropLast(op == .endsWith ? 0 : 1)
                        #expect(seen.unicodeScalars.filter { $0 == "%" }.count >= (op == .contains ? 2 : 1))
                        #expect(Marks.scalars(Marks.literalLike(String(String.UnicodeScalarView(pattern)))) == Marks.scalars(value), "\(op) \(Marks.scalars(value) ?? [])")
                    }
                    let back = read(text)
                    #expect(back.map(\.op) == [op] && Marks.scalars(back.first?.values.first) == Marks.scalars(value), "\(op) \(Marks.scalars(value) ?? [])")
                }
                // A column’s name too.
                let column = written(RelationalCondition(column: value, values: ["1"]))
                #expect(Marks.scalars(read(column).first?.column) == Marks.scalars(value), "\(Marks.scalars(value) ?? [])")
                let sorted = dialect.orderByClause([RelationalSortColumn(column: value)])
                #expect(Marks.scalars(dialect.readSort(sorted).first?.column) == Marks.scalars(value), "\(Marks.scalars(value) ?? [])")
            }
        }
    }

    @Test("A JSON key whose quote or backslash is joined to another character stays inside its path, and reads back: catches a key that ends the path early")
    func joinedJSONKeys() {
        typealias Marks = SQLServerJoinedMarks
        for mark in ["\"", "\\", "'", "."] {
            for key in Marks.texts(with: mark) {
                let path = SQLServerConditionWriter.jsonPath(forKey: key)
                // Between the path’s quotes, every quote and backslash is one the server reads as escaped.
                var inside = Array(path.unicodeScalars.dropFirst(3).dropLast())[...]
                var read = String.UnicodeScalarView()
                while let scalar = inside.popFirst() {
                    #expect(scalar != "\"", "\(Marks.scalars(key) ?? [])")
                    if scalar == "\\" { if let escaped = inside.popFirst() { read.append(escaped) } } else { read.append(scalar) }
                }
                #expect(Marks.scalars(String(read)) == Marks.scalars(key), "\(Marks.scalars(key) ?? [])")
                #expect(Marks.scalars(SQLServerConditionReader.key(inJSONPath: path)) == Marks.scalars(key), "\(Marks.scalars(key) ?? [])")
                let back = self.read(written(RelationalCondition(column: "doc", op: .hasKey, values: [key])))
                #expect(back.map(\.op) == [.hasKey] && Marks.scalars(back.first?.values.first) == Marks.scalars(key), "\(Marks.scalars(key) ?? [])")
            }
        }
        #expect(SQLServerConditionReader.key(inJSONPath: "$.a" + Marks.sign + ".b") == nil)
        #expect(SQLServerConditionReader.key(inJSONPath: "$.name") == "name" && SQLServerConditionReader.key(inJSONPath: "lax $.\"a b\"") == "a b")
    }

    @Test("A filter that starts with a combining mark is read without failing, and a string that does is a value: catches the app stopping, or the value taken for SQL")
    func textThatStartsWithAMark() {
        let accent = SQLServerJoinedMarks.accent
        for text in [accent, accent + " = 1", accent + "name = 'x'", "'" + accent, "[" + accent, "name LIKE '" + accent + "%'", "(" + accent, "name = N" + accent] {
            let root = dialect.readConditions(text)
            #expect(root.items.count <= 1)
            _ = dialect.clauseProblem(in: text)
            _ = dialect.pageSQL(RelationalTableQuery(object: SQLServerQueryTables.orders, whereClause: text, orderBy: text), offset: 0, limit: 1, identity: ["id"])
            _ = dialect.reading(RelationalQueryBuilder(), whereClause: text, orderBy: text)
        }
        let rows = read("name = '" + accent + "' AND code = N'" + accent + "x'")
        #expect(rows.map(\.valuesAreExpressions) == [false, false] && rows.map { SQLServerJoinedMarks.scalars($0.values.first) } == [[0x301], [0x301, 0x78]])
        let like = read("name LIKE N'" + accent + "%'")
        #expect(like.map(\.op) == [.startsWith] && SQLServerJoinedMarks.scalars(like.first?.values.first) == [0x301])
    }
}
