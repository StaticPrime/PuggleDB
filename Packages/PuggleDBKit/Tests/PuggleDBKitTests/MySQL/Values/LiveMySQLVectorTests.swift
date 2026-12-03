import Foundation
import Testing
@testable import PuggleDBKit

/// MySQL 9’s VECTOR end to end on every live server the run started that has it (9.7 and 26.10): values through text
/// and binary rows, the catalog’s type, row changes, filters, CSV and JSON exports imported again, a dump restored, a
/// table copy and Generate Scripts with rows, every vector kept to its last bit. A VECTOR column takes no text (6136) and
/// can’t be cast to text (1210), so each of these must go through `STRING_TO_VECTOR` or the vector’s own bytes.
@Suite("Live: MySQL vectors", .enabled(if: MySQLLive.isAvailable), .inTurns, .timeLimit(.minutes(5)))
struct LiveMySQLVectorTests {
    static let create = "CREATE TABLE vec (id INT NOT NULL PRIMARY KEY, label VARCHAR(10) NULL, e VECTOR(3) NULL, wide VECTOR NULL)"
    static let insert = """
        INSERT INTO vec VALUES (1, 'a', STRING_TO_VECTOR('[1,2.5,-3]'), NULL),
            (2, 'b', STRING_TO_VECTOR('[0.1,1e-7,3.4028235e38]'), STRING_TO_VECTOR('[1,2,3,4,5]')), (3, 'c', NULL, NULL)
        """
    /// The rows as PuggleDB reads them: each vector as the shortest text that gives its numbers back.
    static let expected: [RelationalRow] = [["1", "a", "[1,2.5,-3]", nil], ["2", "b", "[0.1,0.0000001,3.4028235e38]", "[1,2,3,4,5]"], ["3", "c", nil, nil]]
    /// The rows exactly, vectors as their bytes.
    static let exact = "SELECT id, label, HEX(e), HEX(wide) FROM vec ORDER BY id"

    /// Runs `body` in a scratch database holding `vec`, on a server that has VECTOR.
    static func withVectors(_ suite: String, on server: MySQLLive.Server, _ body: (any MySQLSession, String) async throws -> Void) async throws {
        guard MySQLLive.isAvailable(server), try await MySQLLive.facts(of: server).hasVector else { return }
        try await MySQLLive.withScratchDatabase(suite, on: server) { session, database in
            try await LiveMySQLTransfer.run([create, insert], in: database, session: session)
            try await body(session, database)
        }
    }

    @Test("Vectors read the same through text and binary rows, as vector(n) columns in results and the catalog, and change by key and by filter: catches a vector written as text, which MySQL refuses",
          arguments: MySQLLive.Server.allCases)
    func valuesChangesAndFilters(server: MySQLLive.Server) async throws {
        try await Self.withVectors("vector_values", on: server) { session, database in
            let text = try await session.query("SELECT id, label, e, wide FROM vec ORDER BY id", in: database)
            #expect(text.rows == Self.expected)
            #expect(text.columns[2].type.name == "vector(3)" && text.columns[2].type.category == .vector)
            #expect(text.columns[3].type.name == "vector(2048)")
            let binary = try await session.query("SELECT id, label, e, wide FROM vec WHERE id > ? ORDER BY id", parameters: [RelationalParameter(value: "0")], in: database)
            #expect(binary.rows == Self.expected)

            let table = RelationalObjectRef(database: database, schema: "", name: "vec")
            let details = try await MySQLCatalogReader(server: session.server).mysqlDetails(of: table, session: session).details
            let column = try #require(details.columns.first { $0.name == "e" })
            #expect(column.type.name == "vector(3)" && column.type.category == .vector)

            // Row changes by key, read back as stored.
            let dialect = MySQLDialect(server: session.server)
            let changes = RelationalRowChanges(updates: [RelationalRowChanges.RowKey(values: ["id": "1"]): ["e": "[3,2,1]"]],
                                               inserts: [["id": "4", "label": "d", "e": "[0.5,0.25,0.125]", "wide": nil]])
            for statement in try dialect.rowChangeStatements(changes, table: details, literals: false) {
                _ = try await session.execute(statement.sql, parameters: statement.parameters, in: database)
            }
            #expect(try await LiveMySQLTransfer.query("SELECT id, e FROM vec WHERE id IN (1, 4) ORDER BY id", in: database, session: session)
                == [["1", "[3,2,1]"], ["4", "[0.5,0.25,0.125]"]])

            // Filters, written and read back.
            let types = Dictionary(details.columns.map { ($0.name, $0.type) }, uniquingKeysWith: { first, _ in first })
            func ids(_ condition: RelationalCondition) async throws -> [String] {
                let clause = dialect.whereClause(RelationalConditionGroup(items: [.condition(condition)]), types: types)
                let again = dialect.whereClause(dialect.readConditions(clause), types: types)
                #expect(again == clause, "\(clause) read back as \(again)")
                let query = RelationalTableQuery(object: table, whereClause: clause, orderBy: "id")
                return try await session.query(dialect.selectSQL(query), in: database).rows.compactMap { $0.first ?? nil }
            }
            #expect(try await ids(RelationalCondition(column: "e", values: ["[0.1,0.0000001,3.4028235e38]"])) == ["2"])
            #expect(try await ids(RelationalCondition(column: "e", op: .isIn, values: ["[3,2,1]", "[0.5,0.25,0.125]"])) == ["1", "4"])
            #expect(try await ids(RelationalCondition(column: "e", op: .isNull)) == ["3"])
            #expect(try await ids(RelationalCondition(column: "e", op: .contains, values: ["e-07"])) == ["2"])
        }
    }

    @Test("Vectors survive a CSV and a JSON export imported again, a dump restored, a table copy and Generate Scripts with rows, to the last bit: catches CAST(vector AS CHAR) refused, or text a VECTOR column won’t take",
          arguments: MySQLLive.Server.allCases)
    func transfers(server: MySQLLive.Server) async throws {
        try await Self.withVectors("vector_from", on: server) { source, from in
            let original = try await LiveMySQLTransfer.query(Self.exact, in: from, session: source)
            #expect(original.count == 3 && original[0][2] == "0000803F00002040000040C0")
            try await LiveMySQLTransfer.run(["CREATE TABLE vec_csv LIKE vec", "CREATE TABLE vec_json LIKE vec"], in: from, session: source)
            let ref = RelationalObjectRef(database: from, schema: "", name: "vec")
            try await RelationalTransferTest.withFolder { folder in
                // Exports carry the text PuggleDB shows; imports turn it back into vectors.
                let csv = folder.appendingPathComponent("vec.csv")
                let json = folder.appendingPathComponent("vec.json")
                for (format, file) in [(RelationalExportFormat.csv(CSVExportOptions()), csv), (.json(lines: false, pretty: true), json)] {
                    let report = try await RelationalExportJob(source: .object(ref, nil), format: format, destination: .file(file)).run(session: source)
                    #expect(report.documents == 3)
                }
                for (format, file, table) in [(RelationalImportFormat.csv(delimiter: ",", hasHeader: true, nullText: ""), csv, "vec_csv"), (.json, json, "vec_json")] {
                    let target = RelationalObjectRef(database: from, schema: "", name: table)
                    let report = try await RelationalImportJob(file: file, format: format, target: target, method: .bulkLoad).run(session: source)
                    #expect(report.documents == 3 && report.failed == 0, "\(table): \(report.issues)")
                    #expect(try await LiveMySQLTransfer.query(Self.exact.replacingOccurrences(of: "FROM vec", with: "FROM \(table)"), in: from, session: source) == original)
                }

                // A dump, restored into another database.
                try await MySQLLive.withScratchDatabase("vector_dump", on: server) { target, into in
                    let file = folder.appendingPathComponent("vec.sql")
                    let report = try await MySQLDatabaseDump(scope: .objects([ref]), file: file).run(session: source)
                    #expect(report.documents == 1 && !report.wasStopped)
                    let outcome = try await MySQLScriptRestore(script: .file(file), database: into).run(session: target)
                    #expect(outcome.failed == 0, "\(outcome.summary)")
                    #expect(try await LiveMySQLTransfer.query(Self.exact, in: into, session: target) == original)
                }
            }

            // A table copy, and Generate Scripts with its rows.
            try await MySQLLive.withScratchDatabase("vector_copy", on: server) { target, into in
                let report = try await RelationalTableCopy(sources: [ref], targetDatabase: into, targetSchema: "").run(from: source, to: target)
                #expect(report.issues.isEmpty && report.failed == 0 && report.documents == 3, "\(report.issues)")
                #expect(try await LiveMySQLTransfer.query(Self.exact, in: into, session: target) == original)
                #expect(try await LiveMySQLTransfer.tableDefinitions(of: into, session: target)["vec"] == LiveMySQLTransfer.tableDefinitions(of: from, session: source)["vec"])
            }
            try await MySQLLive.withScratchDatabase("vector_script", on: server) { target, into in
                let script = try await source.dialect.as(MySQLDialect.self).scriptObjects([.object(ref, .table)], options: RelationalScriptOptions(data: .schemaAndData),
                                                                                       session: source) { _ in }
                for statement in MySQLCatalogScriptSplitter.statements(script) {
                    _ = try await target.execute(statement, in: into)
                }
                #expect(try await LiveMySQLTransfer.query(Self.exact, in: into, session: target) == original)
            }
        }
    }
}
