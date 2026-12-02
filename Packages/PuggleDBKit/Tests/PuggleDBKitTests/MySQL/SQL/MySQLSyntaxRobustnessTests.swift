import Foundation
import Testing
@testable import PuggleDBKit

/// The syntax layer on text as it’s being typed: every prefix of real scripts, and scripts with characters dropped or
/// doubled, through every entry point the editor calls on each keystroke.
@Suite("MySQL syntax on unfinished text", .timeLimit(.minutes(2)))
struct MySQLSyntaxRobustnessTests {
    /// Scripts with a bit of everything.
    static let corpus: [String] = [
        "SELECT o.id, `Order Lines`.total FROM shop.orders AS o JOIN `Order Lines` ON o.id = `Order Lines`.id WHERE o.total > ? AND name = :name -- note\n",
        "DELIMITER //\nCREATE PROCEDURE p(IN a INT)\nBEGIN\n  DECLARE x INT DEFAULT 0;\n  IF a > 0 THEN SET x = a; ELSE SET x = 0; END IF;\n"
            + "  lbl: WHILE x > 0 DO SET x = x - 1; END WHILE lbl;\nEND//\nDELIMITER ;\nCALL p(1);",
        "/*!40101 SET NAMES utf8mb4 */;\nDELIMITER ;;\n/*!50003 CREATE*/ /*!50017 DEFINER=`a`@`%`*/ /*!50003 TRIGGER t BEFORE INSERT ON x FOR EACH ROW BEGIN "
            + "SET NEW.a = 1; END */;;\nDELIMITER ;",
        "INSERT INTO t (a, b) VALUES (1, 'it''s'), (2, \"x\\\"y\") ON DUPLICATE KEY UPDATE a = VALUES(a); SELECT @@global.max_connections, @v := 1, "
            + "_utf8mb4'é😀', X'1F', b'101', 0x1F \\G",
        "WITH RECURSIVE c (n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM c WHERE n < 5) SELECT /*+ BKA(c) */ n, CASE WHEN n > 2 THEN 'big' ELSE 'small' END "
            + "FROM c FOR UPDATE; # end\nCREATE TABLE t2 (id INT NOT NULL, j JSON, PRIMARY KEY (id)) ENGINE=InnoDB;",
    ]

    /// Every third prefix of the corpus, and copies with a character dropped or doubled at many places.
    static var variants: [String] {
        var result: [String] = []
        for script in corpus {
            let units = Array(script.utf16)
            for end in stride(from: 0, through: units.count, by: 3) { result.append(String(decoding: units[0..<end], as: UTF16.self)) }
            for index in stride(from: 0, to: units.count, by: 7) {
                var dropped = units
                dropped.remove(at: index)
                result.append(String(decoding: dropped, as: UTF16.self))
                var doubled = units
                doubled.insert(units[index], at: index)
                result.append(String(decoding: doubled, as: UTF16.self))
            }
        }
        return result
    }

    @Test("Every entry point takes any text without failing, and formatting never changes more than layout: catches a crash on a half-typed script")
    func anyText() {
        let dialect = MySQLSyntaxTesting.dialect
        let catalog = MySQLCompletionTests.catalog
        for text in Self.variants {
            let length = (text as NSString).length
            let tokens = dialect.tokens(in: text)
            #expect(tokens.allSatisfy { NSMaxRange($0.range) <= length })
            let statements = dialect.statements(in: text)
            #expect(statements.allSatisfy { NSMaxRange($0.range) <= length && MySQLSyntaxTesting.text($0.range, in: text) == $0.text })
            _ = try? dialect.batches(in: text)
            _ = try? MySQLScript(text, range: NSRange(location: length / 2, length: length - length / 2))
            _ = MySQLStatementSafety.check(text)
            _ = dialect.changesData(text)
            _ = dialect.parameterNames(in: text)
            _ = dialect.prepare(text, values: ["?1": "1", ":name": "x"])
            _ = dialect.clauseProblem(in: text)
            let formatted = dialect.format(text)
            #expect(formatted == text || dialect.statements(in: formatted).count == statements.count)
            for cursor in Set([0, length / 3, length / 2, length]) {
                _ = dialect.statement(at: cursor, in: text)
                _ = dialect.batch(at: cursor, in: text)
                _ = dialect.completions(in: text, cursor: cursor, catalog: catalog)
            }
        }
    }

    @Test("Statements read back from a script’s batches split the same, piece by piece: catches a script whose pieces disagree with the whole")
    func batchesAgree() throws {
        for script in Self.corpus {
            let read = try MySQLScript(script)
            #expect(read.statements.map(\.text) == MySQLSyntaxTesting.statementTexts(script))
            for statement in read.statements {
                let again = try MySQLScript(statement.text, options: MySQLScriptOptions(delimiter: statement.delimiter))
                #expect(again.statements.map(\.text) == [statement.text], "\(statement.text)")
            }
        }
    }
}
