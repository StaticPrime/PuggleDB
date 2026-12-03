import Foundation
import Testing
@testable import PuggleDBKit

/// The shared relational model: the builder’s saved form, its SQL through a dialect, row identity, columns, script
/// options and rows as text.
@Suite("Relational model", .timeLimit(.minutes(1)))
struct RelationalModelTests {
    /// A builder as PostgreSQL’s table tabs saved it before the model was shared, keys sorted.
    private static let savedBuilder = #"{"columns":[{"column":"id","id":"00000000-0000-0000-0000-000000000005"}],"isSortEnabled":false,"isWhereEnabled":true,"#
        + #""root":{"id":"00000000-0000-0000-0000-000000000001","isEnabled":true,"items":[{"condition":{"_0":{"column":"status","id":"00000000-0000-0000-0000-000000000002","#
        + #""isEnabled":true,"op":"=","values":["new"],"valuesAreExpressions":false}}},{"group":{"_0":{"id":"00000000-0000-0000-0000-000000000003","isEnabled":true,"#
        + #""items":[],"match":"none"}}}],"match":"all"},"sort":[{"ascending":false,"column":"created_at","id":"00000000-0000-0000-0000-000000000004","#
        + #""isExpression":false,"nullsFirst":true}]}"#

    private static func id(_ last: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", last))!
    }

    // MARK: The builder

    @Test("A builder PostgreSQL saved reads back and writes out byte for byte: catches saved table filters lost when the model moved")
    func savedBuilderShape() throws {
        let builder = try JSONDecoder().decode(PGQueryBuilder.self, from: Data(Self.savedBuilder.utf8))
        let expected = RelationalQueryBuilder(
            root: RelationalConditionGroup(id: Self.id(1), items: [.condition(RelationalCondition(id: Self.id(2), column: "status", values: ["new"])),
                                                                   .group(RelationalConditionGroup(id: Self.id(3), match: .none))]),
            sort: [RelationalSortColumn(id: Self.id(4), column: "created_at", ascending: false, nullsFirst: true)],
            columns: [RelationalSelectColumn(id: Self.id(5), column: "id")], isSortEnabled: false)
        #expect(builder == expected)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        #expect(String(decoding: try encoder.encode(expected), as: UTF8.self) == Self.savedBuilder)
    }

    @Test("Through a dialect, a switched-off section writes nothing and the columns come from the dialect: catches a disabled filter still sent")
    func dialectClauses() {
        let dialect = ClauseDialect()
        var builder = RelationalQueryBuilder()
        builder.add(RelationalCondition(column: "status", values: ["new"]))
        builder.sortBy("id", ascending: false)
        builder.columns = [RelationalSelectColumn(column: "id")]
        let object = RelationalObjectRef(database: "shop", schema: "dbo", name: "orders")
        #expect(builder.tableQuery(for: object, types: [:], using: dialect)
            == RelationalTableQuery(object: object, whereClause: "status = 'new'", orderBy: "id DESC", columns: ["[id]"]))
        builder.isWhereEnabled = false
        builder.isSortEnabled = false
        #expect(builder.whereClause(using: dialect, types: [:]) == "" && builder.orderByClause(using: dialect) == "")
    }

    @Test("A dropped column changes an operator its category can’t take to equals, and takes a dragged value: catches @> left on a text column")
    func dropColumnByCategory() throws {
        var builder = RelationalQueryBuilder()
        let contains = RelationalCondition(op: .containsValue)
        let custom = RelationalCondition(op: .custom, values: ["x > 1"])
        let isTrue = RelationalCondition(op: .isTrue)
        builder.add(contains)
        builder.add(custom)
        builder.add(isTrue)
        builder.dropColumn("tags", value: "a", category: .array, onto: contains.id)
        builder.dropColumn("note", value: "hi", category: .text, onto: custom.id)
        builder.dropColumn("total", value: nil, category: .decimal, onto: isTrue.id)
        #expect(builder.condition(contains.id)?.op == .containsValue && builder.condition(contains.id)?.values == ["a"])
        #expect(builder.condition(custom.id)?.op == .equals && builder.condition(custom.id)?.values == ["hi"])
        #expect(builder.condition(isTrue.id)?.op == .equals && builder.condition(isTrue.id)?.column == "total")
    }

    // MARK: Tables and columns

    @Test("Rows are found by the primary key, else a unique not-null key, else a unique index that isn’t filtered: catches tables wrongly read-only")
    func rowIdentity() {
        let object = RelationalObject(ref: RelationalObjectRef(database: "shop", schema: "dbo", name: "t"), kind: .table)
        let columns = [RelationalColumnInfo(name: "id", position: 1, type: RelationalTestTypes.int, isNullable: false),
                       RelationalColumnInfo(name: "code", position: 2, type: RelationalTestTypes.nvarchar, isNullable: false),
                       RelationalColumnInfo(name: "note", position: 3, type: RelationalTestTypes.nvarchar)]
        let primary = RelationalConstraint(name: "pk", kind: .primaryKey, columns: ["id"])
        let unique = RelationalConstraint(name: "uq", kind: .unique, columns: ["code"])
        let filtered = RelationalIndex(name: "ix_f", keys: [RelationalIndexKey(column: "id")], isUnique: true, predicate: "id > 0")
        let index = RelationalIndex(name: "ix", keys: [RelationalIndexKey(column: "code")], isUnique: true)
        let nullable = RelationalIndex(name: "ix_n", keys: [RelationalIndexKey(column: "note")], isUnique: true)
        #expect(RelationalTableDetails(object: object, columns: columns, constraints: [unique, primary]).rowIdentity == ["id"])
        #expect(RelationalTableDetails(object: object, columns: columns, constraints: [unique]).rowIdentity == ["code"])
        #expect(RelationalTableDetails(object: object, columns: columns, indexes: [filtered, index]).rowIdentity == ["code"])
        #expect(RelationalTableDetails(object: object, columns: columns, indexes: [filtered, nullable]).rowIdentity.isEmpty)
    }

    @Test("Computed, row-version, generated-always and always-identity columns aren’t written, and what may be left out is: catches an INSERT naming a computed column")
    func columnFlags() {
        func column(_ change: (inout RelationalColumnInfo) -> Void) -> RelationalColumnInfo {
            var info = RelationalColumnInfo(name: "c", position: 1, type: RelationalTestTypes.int, isNullable: false)
            change(&info)
            return info
        }
        #expect(column { _ in }.isWritable && !column { _ in }.mayBeOmitted)
        #expect(!column { $0.computedExpression = "a + b" }.isWritable && column { $0.computedExpression = "a + b" }.mayBeOmitted)
        #expect(!column { $0.isRowVersion = true }.isWritable && !column { $0.isGeneratedAlways = true }.isWritable)
        #expect(!column { $0.identity = .always }.isWritable && column { $0.identity = .byDefault }.isWritable)
        #expect(column { $0.defaultExpression = "(getdate())" }.mayBeOmitted)
    }

    @Test("Script options missing from a saved preset read as their defaults: catches presets lost when an option is added")
    func scriptOptionDefaults() throws {
        let options = try JSONDecoder().decode(RelationalScriptOptions.self, from: Data(#"{"checkExistence": true, "data": "schemaAndData"}"#.utf8))
        #expect(options == RelationalScriptOptions(checkExistence: true, data: .schemaAndData))
        let all = RelationalScriptOptions(includeUse: true, includePermissions: true, includeStatistics: true, targetVersion: 15, data: .dataOnly, rowsPerInsert: 50)
        #expect(try JSONDecoder().decode(RelationalScriptOptions.self, from: JSONEncoder().encode(all)) == all)
    }

    @Test("Definition targets name their object and database, and capabilities don’t share bits: catches two options read as one")
    func targetsAndCapabilities() {
        let ref = RelationalObjectRef(database: "shop", schema: "dbo", name: "orders")
        #expect(RelationalDefinitionTarget.index(ref, "ix").name == "ix" && RelationalDefinitionTarget.index(ref, "ix").database == "shop")
        #expect(RelationalDefinitionTarget.other(kind: "login", database: nil, schema: nil, name: "pug", parent: nil).database == nil)
        let all: [RelationalCapabilities] = [.schemas, .sequences, .materializedViews, .roles, .explainAnalyze, .transactionalDDL, .bulkLoad,
                                             .crossDatabaseQueries, .multipleResultSets, .batches, .returnStatus, .identityColumns, .computedColumns,
                                             .filteredIndexes, .includedColumns, .clusteredIndexes, .rowVersion, .temporalTables, .graphTables,
                                             .ledgerTables, .memoryOptimizedTables, .extendedProperties, .liveQueryStatistics, .switchesDatabases, .synonyms]
        #expect(Set(all.map(\.rawValue)).count == all.count && all.allSatisfy { $0.rawValue.nonzeroBitCount == 1 })
        #expect(ref.displayName == "dbo.orders" && RelationalObjectRef(database: "shop", schema: "", name: "t").displayName == "t")
    }

    // MARK: Rows as text

    @Test("Rows as text read each column’s category: numbers and booleans bare in JSON (1 and 0 too), JSON values as JSON: catches money written as a string")
    func rowsText() {
        let columns = [RelationalColumn(name: "total", type: RelationalColumnType(name: "money", category: .money)),
                       RelationalColumn(name: "paid", type: RelationalTestTypes.bit),
                       RelationalColumn(name: "data", type: RelationalColumnType(name: "json", category: .json)),
                       RelationalColumn(name: "note", type: RelationalTestTypes.nvarchar)]
        let json = RelationalRowsText.text(columns: columns, rows: [["12.3400", "1", #"{"a":1}"#, nil]], format: .json)
        #expect(json == "[\n  {\n    \"total\": 12.3400,\n    \"paid\": true,\n    \"data\": {\n      \"a\": 1\n    },\n    \"note\": null\n  }\n]")
        #expect(RelationalRowsText.text(columns: columns, rows: [["1", "0", "{}", "a,b"]], format: .csv, includesHeader: false) == "1,0,{},\"a,b\"")
        #expect(RelationalRowsText.kind(of: .integer) == .number && RelationalRowsText.kind(of: .uuid) == .text)
    }

    @Test("A mark that joins the character before it hides nothing that copied rows escape: catches a quote that ends its CSV cell, or a pipe its Markdown cell, with a combining mark after it")
    func rowsTextCombiningMarks() {
        let columns = [RelationalColumn(name: "note", type: RelationalTestTypes.nvarchar)]
        func copied(_ value: String, _ format: RelationalRowsText.Format) -> [Unicode.Scalar] {
            Array(RelationalRowsText.text(columns: columns, rows: [[value]], format: format, includesHeader: false).unicodeScalars)
        }
        for mark in ["\u{300}", "\u{301}", "\u{FE0F}", "\u{200C}", "\u{20E3}", "\u{1F3FB}"] {
            #expect(copied("a\"" + mark + ",b", .csv) == Array(("\"a\"\"" + mark + ",b\"").unicodeScalars))
            #expect(copied("a\"" + mark + "\tb", .tsv) == Array(("\"a\"\"" + mark + "\tb\"").unicodeScalars))
            #expect(copied("a|" + mark + "b", .markdown) == Array(("| note |\n| --- |\n| a\\|" + mark + "b |").unicodeScalars))
            #expect(copied("<" + mark + "&" + mark, .html) == Array(("<table>\n  <tbody>\n    <tr><td>&lt;" + mark + "&amp;" + mark + "</td></tr>\n  </tbody>\n</table>").unicodeScalars))
        }
        for format in [RelationalRowsText.Format.html, .markdown] {
            #expect(RelationalRowsText.text(columns: columns, rows: [["a\r\nb\rc\n\nd"]], format: format).contains("a<br>b<br>c<br><br>d"))
        }
    }
}

/// A dialect’s clause writing, enough for the builder’s helpers: names in brackets, values as string literals.
private struct ClauseDialect: RelationalQueryWriting {
    var conditionOperators: [RelationalConditionOperator] { [.equals] }
    var transactionVerbs: (begin: String, commit: String, rollback: String) { ("BEGIN TRANSACTION", "COMMIT", "ROLLBACK") }

    func whereClause(_ root: RelationalConditionGroup, types: [String: RelationalColumnType]) -> String {
        root.items.compactMap(\.condition).map { "\($0.column) = '\($0.values.first ?? "")'" }.joined(separator: " AND ")
    }

    func orderByClause(_ sort: [RelationalSortColumn]) -> String {
        sort.map { $0.column + ($0.ascending ? "" : " DESC") }.joined(separator: ", ")
    }

    func selectList(_ columns: [RelationalSelectColumn]) -> [String] { columns.map { "[" + $0.column + "]" } }
    func pageSQL(_ query: RelationalTableQuery, offset: Int, limit: Int, identity: [String]) -> String { "" }
    func countSQL(_ query: RelationalTableQuery) -> String { "" }
    func selectSQL(_ query: RelationalTableQuery) -> String { "" }
    func readConditions(_ whereClause: String) -> RelationalConditionGroup { RelationalConditionGroup() }
    func readSort(_ orderBy: String) -> [RelationalSortColumn] { [] }

    func rowChangeStatements(_ changes: RelationalRowChanges, table: RelationalTableDetails, literals: Bool) throws
        -> [(sql: String, parameters: [RelationalParameter])] {
        []
    }

    func insertStatements(into table: RelationalObjectRef, columns: [RelationalColumn], rows: [RelationalRow], rowsPerStatement: Int) -> [String] { [] }
}
