import Foundation
import Testing
@testable import PuggleDBKit

/// MySQL’s words against every live server the run started: each word the server reserves (`information_schema.KEYWORDS`)
/// is one PuggleDB quotes, so names spelled like them work on every version, MySQL 9.7’s EXTERNAL and LIBRARY included.
@Suite("Live: MySQL keywords", .enabled(if: MySQLLive.isAvailable), .inTurns, .timeLimit(.minutes(5)))
struct LiveMySQLKeywordTests {
    @Test("Every word the server reserves is one PuggleDB quotes, and a table and column named like the newest ones are made, filtered and scripted: catches a word a newer version reserves left bare",
          arguments: MySQLLive.Server.allCases)
    func reservedWords(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLLive.withScratchDatabase("keywords", on: server) { session, database in
            let reserved = try await session.query("SELECT LOWER(WORD) FROM information_schema.KEYWORDS WHERE RESERVED = 1", in: "").rows.compactMap { $0.first ?? nil }
            #expect(reserved.count > 200)
            let missing = reserved.filter { !MySQLVocabulary.reservedKeywords.contains($0) }
            #expect(missing.isEmpty, "\(session.server.serverDescription) reserves \(missing.joined(separator: ", ")), which PuggleDB doesn’t quote")
            let dialect = MySQLDialect(server: session.server)
            for word in ["external", "library", "qualify", "order"] where reserved.contains(word) {
                let table = RelationalObjectRef(database: database, schema: "", name: word)
                #expect(dialect.quoteIdentifier(word) == "`\(word)`")
                for statement in dialect.createTable(table, columns: [RelationalColumnDraft(name: "id", type: "int", isNullable: false),
                                                                      RelationalColumnDraft(name: word, type: "varchar(10)")], comment: "") {
                    _ = try await session.execute(statement, in: database)
                }
                _ = try await session.execute("INSERT INTO \(dialect.qualifiedName(table)) VALUES (1, 'x')", in: database)
                let filter = dialect.whereClause(RelationalConditionGroup(items: [.condition(RelationalCondition(column: word, values: ["x"]))]),
                                                 types: [word: RelationalColumnType(name: "varchar(10)", category: .text)])
                let found = try await session.query(dialect.selectSQL(RelationalTableQuery(object: table, whereClause: filter)), in: database)
                #expect(found.rows.count == 1, "\(word): \(filter)")
            }
        }
    }
}
