import Foundation
import Testing
@testable import PuggleDBKit

/// MySQL scripts read into statements: `DELIMITER` commands, stored programs’ compound bodies with and without them,
/// strings and comments that hold delimiters, client commands, lines and ranges, and pieces of a long script.
@Suite("MySQL scripts and DELIMITER", .timeLimit(.minutes(1)))
struct MySQLScriptTests {
    // MARK: DELIMITER

    @Test("A procedure between DELIMITER lines is one statement, its delimiter taken off and the DELIMITER lines left out: catches a body split at its first semicolon")
    func procedure() throws {
        let script = "DELIMITER //\nCREATE PROCEDURE p()\nBEGIN\n  SELECT 1;\n  SELECT 2;\nEND//\nDELIMITER ;\nCALL p();\n"
        let read = try MySQLScript(script)
        #expect(read.statements.map(\.text) == ["CREATE PROCEDURE p()\nBEGIN\n  SELECT 1;\n  SELECT 2;\nEND", "CALL p()"])
        #expect(read.statements.map(\.startLine) == [2, 8])
        #expect(read.statements.map(\.delimiter) == ["//", ";"])
        #expect(read.statements.map(\.isStoredProgram) == [true, false])
        #expect(read.statements.map { $0.terminator.map { MySQLSyntaxTesting.text($0, in: script) } } == ["//", ";"])
        #expect(read.delimiter == ";")
    }

    @Test("A trigger whose END touches $$, an event ended by ;;, and a function between DELIMITER lines each stay whole: catches END$$ read as a name")
    func triggersEventsFunctions() throws {
        let script = """
        DELIMITER $$
        CREATE TRIGGER trg BEFORE INSERT ON t FOR EACH ROW
        BEGIN
          IF NEW.a < 0 THEN SET NEW.a = 0; END IF;
        END$$
        CREATE FUNCTION f(x INT) RETURNS INT DETERMINISTIC
        BEGIN
          RETURN x + 1;
        END $$
        DELIMITER ;;
        CREATE EVENT e ON SCHEDULE EVERY 1 DAY DO
        BEGIN
          DELETE FROM log WHERE at < NOW() - INTERVAL 7 DAY;
        END ;;
        DELIMITER ;
        SELECT f(1);
        """
        let read = try MySQLScript(script)
        #expect(read.statements.count == 4)
        #expect(read.statements[0].text.hasPrefix("CREATE TRIGGER") && read.statements[0].text.hasSuffix("END IF;\nEND"))
        #expect(read.statements[1].text.hasSuffix("RETURN x + 1;\nEND"))
        #expect(read.statements[2].text.hasPrefix("CREATE EVENT") && read.statements[2].text.hasSuffix("DAY;\nEND"))
        #expect(read.statements[3].text == "SELECT f(1)")
        #expect(read.statements.map(\.delimiter) == ["$$", "$$", ";;", ";"])
    }

    @Test("A dump’s triggers in /*! comments under DELIMITER ;; stay whole, comment markers included: catches a restore that breaks a dumped trigger")
    func dumpedTrigger() throws {
        let script = """
        /*!40101 SET @OLD_CHARACTER_SET_CLIENT=@@CHARACTER_SET_CLIENT */;
        DELIMITER ;;
        /*!50003 CREATE*/ /*!50017 DEFINER=`admin`@`%`*/ /*!50003 TRIGGER `trg` BEFORE INSERT ON `t` FOR EACH ROW BEGIN
          SET NEW.x = 1;
        END */;;
        DELIMITER ;
        /*!40101 SET CHARACTER_SET_CLIENT = @OLD_CHARACTER_SET_CLIENT */;
        """
        let texts = try MySQLSyntaxTesting.batchTexts(script)
        #expect(texts.count == 3)
        #expect(texts[0] == "/*!40101 SET @OLD_CHARACTER_SET_CLIENT=@@CHARACTER_SET_CLIENT */")
        #expect(texts[1].hasPrefix("/*!50003 CREATE*/") && texts[1].hasSuffix("SET NEW.x = 1;\nEND */"))
        #expect(try MySQLScript(script).statements[1].isStoredProgram)
    }

    @Test("Under another delimiter a semicolon still ends a statement that isn’t a stored program, but not one that is: catches SELECT 1; SELECT 2 sent together")
    func semicolonsUnderOtherDelimiters() throws {
        #expect(try MySQLSyntaxTesting.batchTexts("DELIMITER //\nSELECT 1; SELECT 2//\nDELIMITER ;") == ["SELECT 1", "SELECT 2"])
        let program = "DELIMITER //\nCREATE PROCEDURE p() SELECT 1; SELECT 2//\nDELIMITER ;"
        #expect(try MySQLSyntaxTesting.batchTexts(program) == ["CREATE PROCEDURE p() SELECT 1; SELECT 2"])
    }

    @Test("DELIMITER is a command only where a statement starts, in any case, and a quoted delimiter may hold spaces: catches a column called delimiter taken for one")
    func delimiterCommands() throws {
        #expect(try MySQLSyntaxTesting.batchTexts("SELECT a,\ndelimiter\nFROM t;") == ["SELECT a,\ndelimiter\nFROM t"])
        #expect(try MySQLSyntaxTesting.batchTexts("delimiter $$\nSELECT 1$$ SELECT 2 $$") == ["SELECT 1", "SELECT 2"])
        #expect(try MySQLSyntaxTesting.batchTexts("SELECT 1; DELIMITER //\nSELECT 2//") == ["SELECT 1", "SELECT 2"])
        #expect(try MySQLSyntaxTesting.batchTexts("DELIMITER '//'\nSELECT 1//") == ["SELECT 1"])
        #expect(try MySQLSyntaxTesting.batchTexts("DELIMITER '$ $'\nSELECT 1$ $ SELECT 2") == ["SELECT 1", "SELECT 2"])
        #expect(try MySQLSyntaxTesting.batchTexts("DELIMITER // -- switch\nSELECT 1//") == ["SELECT 1"])
        #expect(try MySQLSyntaxTesting.batchTexts("\\d //\nSELECT 1//") == ["SELECT 1"])
    }

    // MARK: Stored programs without DELIMITER

    @Test("Without DELIMITER, a stored program’s compound statements keep it whole: BEGIN, WHILE, LOOP, REPEAT, IF, CASE, labels and handlers: catches a body split at a semicolon")
    func compoundBodies() throws {
        let script = """
        CREATE PROCEDURE p()
        BEGIN
          DECLARE i INT DEFAULT 0;
          DECLARE done INT DEFAULT FALSE;
          DECLARE c CURSOR FOR SELECT id FROM t;
          DECLARE CONTINUE HANDLER FOR NOT FOUND SET done = TRUE;
          DECLARE EXIT HANDLER FOR SQLSTATE VALUE '23000', SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
          outer_loop: LOOP
            SET i = i + 1;
            IF i > 5 THEN LEAVE outer_loop; ELSEIF i = 3 THEN ITERATE outer_loop; ELSE SET done = FALSE; END IF;
          END LOOP outer_loop;
          WHILE i > 0 DO SET i = i - 1; END WHILE;
          REPEAT SET i = i + 1; UNTIL i >= 2 END REPEAT;
          CASE i WHEN 2 THEN SELECT 'two'; ELSE BEGIN SELECT 'other'; END; END CASE;
          lbl: BEGIN SELECT 1; END lbl;
        END;
        SELECT 2;
        """
        let texts = try MySQLSyntaxTesting.batchTexts(script)
        #expect(texts.count == 2)
        #expect(texts[0].hasPrefix("CREATE PROCEDURE p()") && texts[0].hasSuffix("END lbl;\nEND"))
        #expect(texts[1] == "SELECT 2")
    }

    @Test("CASE expressions, IF() and REPEAT() functions, and a column called end don’t open or close blocks: catches a body cut short at END, or never ended")
    func expressionsInBodies() throws {
        let script = "CREATE FUNCTION f(a INT) RETURNS INT DETERMINISTIC BEGIN DECLARE r INT; SELECT CASE WHEN a > 0 THEN 1 ELSE 0 END, end, REPEAT('x', 2) "
            + "INTO r, @e, @x FROM ranges LIMIT 1; IF (r > 0) THEN SET r = IF(r > 9, 9, r); END IF; RETURN CASE r WHEN 1 THEN 1 END; END; SELECT 1;"
        let texts = try MySQLSyntaxTesting.batchTexts(script)
        #expect(texts.count == 2 && texts[1] == "SELECT 1")
    }

    @Test("Simple bodies end at their semicolon: a trigger’s SET, a function’s RETURN, an event’s UPDATE, a loadable function: catches the next statement swallowed")
    func simpleBodies() throws {
        let script = """
        CREATE TRIGGER t1 BEFORE INSERT ON t FOR EACH ROW SET NEW.a = 1;
        CREATE TRIGGER t2 AFTER UPDATE ON t FOR EACH ROW FOLLOWS t1 INSERT INTO log VALUES (NEW.id);
        CREATE DEFINER = CURRENT_USER FUNCTION f(x INT) RETURNS VARCHAR(20) CHARSET utf8mb4 COLLATE utf8mb4_bin NO SQL RETURN IF(x > 0, 'yes', 'no');
        CREATE EVENT IF NOT EXISTS e ON SCHEDULE EVERY 1 HOUR STARTS (NOW() + INTERVAL 1 MINUTE) DO UPDATE t SET a = a + 1;
        CREATE FUNCTION udf RETURNS STRING SONAME 'udf.so';
        ALTER EVENT e ON SCHEDULE EVERY 2 HOUR;
        SELECT 2;
        """
        let read = try MySQLScript(script)
        #expect(read.statements.count == 7)
        #expect(read.statements.map(\.isStoredProgram) == [true, true, true, true, true, true, false])
        #expect(read.statements.map(\.startLine) == [1, 2, 3, 4, 5, 6, 7])
    }

    @Test("The code of a routine or library in another language is one string between its $tag$s, with and without DELIMITER, and $ elsewhere is a name’s: catches JavaScript split at its semicolons")
    func foreignCode() throws {
        let code = "let a = 'it''s; '; // $$ \n return `${a}\\`;"
        let function = "CREATE DEFINER = CURRENT_USER FUNCTION f(language INT) RETURNS INT DETERMINISTIC LANGUAGE JAVASCRIPT AS $js$ \(code) $js$"
        let procedure = "CREATE PROCEDURE p(IN a INT) LANGUAGE JAVASCRIPT USING (lib AS l) AS /* ; */ $$ console.log(1); let s = '; $$"
        let library = "CREATE LIBRARY IF NOT EXISTS lib LANGUAGE JAVASCRIPT AS $_1$ export function g() { return 1; } $_1$"
        let script = [function, procedure, library, "SELECT 1 AS $$, 2 AS $x$"].joined(separator: ";\n")
        #expect(try MySQLScript(script).statements.map(\.text) == [function, procedure, library, "SELECT 1 AS $$, 2 AS $x$"])
        #expect(try MySQLScript("DELIMITER //\n\(function)//\n\(library)//\nDELIMITER ;\nSELECT 1").statements.map(\.text) == [function, library, "SELECT 1"])
        // The delimiter in effect comes first.
        #expect(try MySQLScript("DELIMITER $$\nCREATE PROCEDURE p() LANGUAGE JAVASCRIPT AS $$ SELECT 1 $$").statements.map(\.text).last == "SELECT 1")
        let split = MySQLSplit(function)
        let string = try #require(split.source.tokens.last)
        #expect(string.kind == .string && split.source.stringValue(string) == " \(code) ")
        for sql in ["CREATE PROCEDURE p() LANGUAGE SQL SELECT 1 AS $$; SELECT 2 AS $$", "SELECT language x AS $$; SELECT 2 AS $$",
                    "CREATE PROCEDURE p() SELECT language x, 1 AS $$; SELECT 2 AS $$", "CREATE VIEW v AS SELECT language x, 1 AS $$; SELECT 2 AS $$"] {
            #expect(try MySQLScript(sql).statements.count == 2, "\(sql)")
        }
        // Unfinished code runs to the end, as an unfinished string does.
        #expect(try MySQLScript("CREATE FUNCTION f() RETURNS INT LANGUAGE JAVASCRIPT AS $$ a; b").statements.count == 1)
        // A script of one is read as it was written, by a client that looks for the delimiter alone too.
        for statement in [function, procedure, library] {
            let scripted = MySQLCreateStatement.scripted(statement)
            #expect(try MySQLScript(scripted).statements.map(\.text) == [statement])
            let delimiter = String(scripted.dropFirst("DELIMITER ".count).prefix { $0 != "\n" })
            #expect(scripted.components(separatedBy: delimiter).count == 3 && !(delimiter == "$$" && statement.hasSuffix("$")))
        }
    }

    @Test("Statements that only look like stored programs are split at semicolons: catches CREATE TABLE … CASE … END read as a body")
    func notPrograms() throws {
        let script = "CREATE TABLE t (a INT, b INT AS (CASE WHEN a > 0 THEN 1 END)); CREATE DEFINER = `x`@`%` VIEW v AS SELECT 1; ALTER PROCEDURE p COMMENT 'x'; SELECT 3;"
        let read = try MySQLScript(script)
        #expect(read.statements.count == 4 && read.statements.allSatisfy { !$0.isStoredProgram })
    }

    // MARK: Text that holds delimiters

    @Test("Delimiters inside strings, names, comments and hints mean nothing, and a semicolon alone is an empty statement: catches 'a;b' split in two")
    func quotedDelimiters() throws {
        let script = "SELECT 'a;b', \"c;d\", `e;f` -- g;h\n; ;; SELECT /* i;j */ 1, 'DELIMITER //'; SELECT /*+ SET_VAR(sort_buffer_size = 1) */ 2"
        #expect(try MySQLSyntaxTesting.batchTexts(script) == ["SELECT 'a;b', \"c;d\", `e;f`", "SELECT /* i;j */ 1, 'DELIMITER //'",
                                                              "SELECT /*+ SET_VAR(sort_buffer_size = 1) */ 2"])
        #expect(try MySQLSyntaxTesting.batchTexts("SELECT 'it\\'s; fine'; SELECT 2") == ["SELECT 'it\\'s; fine'", "SELECT 2"])
        let plain = MySQLScriptOptions(sqlMode: "NO_BACKSLASH_ESCAPES")
        #expect(try MySQLSyntaxTesting.batchTexts("SELECT 'a\\'; SELECT 2", options: plain) == ["SELECT 'a\\'", "SELECT 2"])
    }

    @Test("\\G and \\g end a statement, comments around statements belong to none, and empty statements are left out: catches \\G sent to the server")
    func terminatorsAndComments() throws {
        #expect(try MySQLSyntaxTesting.batchTexts("SELECT 1\\G SELECT 2\\g\n") == ["SELECT 1", "SELECT 2"])
        #expect(try MySQLSyntaxTesting.batchTexts("-- lead\n/* note */ SELECT 1 -- tail\n; # end\n;;\n/* only */") == ["SELECT 1"])
        #expect(try MySQLScript("").statements.isEmpty && MySQLScript("  \n -- c\n").statements.isEmpty)
    }

    // MARK: Client commands

    @Test("Client commands PuggleDB doesn’t run are refused with a sentence and their line, as is a DELIMITER without a delimiter: catches source or \\! sent to the server")
    func clientCommands() {
        let missing = MySQLSyntaxTesting.scriptError("SELECT 1;\nDELIMITER\nSELECT 2;")
        #expect(missing?.line == 2 && missing?.message == "DELIMITER needs the delimiter to use after it, such as DELIMITER //.")
        #expect(MySQLSyntaxTesting.scriptError("DELIMITER \\\\")?.message == "A delimiter can’t hold a backslash: choose another one, such as //.")
        let source = MySQLSyntaxTesting.scriptError("SELECT 1;\n\nsource /tmp/more.sql")
        #expect(source?.line == 3 && source?.message.hasPrefix("source runs another file") == true)
        #expect(MySQLSyntaxTesting.scriptError("SELECT 1;\n\\! ls")?.message == "\\! runs a shell command, which PuggleDB never does: remove it.")
        #expect(MySQLSyntaxTesting.scriptError("SELECT 1 \\q")?.message.hasPrefix("\\q ends a client’s session") == true)
        #expect(MySQLSyntaxTesting.scriptError("SYSTEM ls")?.errorDescription == "Line 1: SYSTEM runs a shell command, which PuggleDB never does: remove it.")
        #expect(MySQLSyntaxTesting.scriptError("SELECT 1;\nUSE shop;\nHELP 'select';") == nil)
        #expect(MySQLSyntaxTesting.scriptError("SELECT 1;\nquit\n")?.line == 2)
        #expect(MySQLSyntaxTesting.scriptError("exit;")?.message.hasPrefix("exit ends") == true)
        // The editor still splits a script it can’t run.
        #expect(MySQLSyntaxTesting.statementTexts("SELECT 1;\nsource x.sql\nSELECT 2;") == ["SELECT 1", "SELECT 2"])
    }

    @Test("Words that only look like client commands stay SQL: a column called status, source or delimiter, quit in an expression: catches a filter’s column taken for a command")
    func lookalikeCommands() throws {
        #expect(try MySQLSyntaxTesting.batchTexts("status = 'open'") == ["status = 'open'"])
        #expect(try MySQLSyntaxTesting.batchTexts("source IS NULL") == ["source IS NULL"])
        #expect(try MySQLSyntaxTesting.batchTexts("delimiter = ','") == ["delimiter = ','"])
        #expect(try MySQLSyntaxTesting.batchTexts("exit + 1") == ["exit + 1"])
        #expect(MySQLSyntaxTesting.tokens("status = 1").first?.0 == .word)
        #expect(MySQLSyntaxTesting.tokens("DELIMITER ;").first?.0 == .directive)
    }

    // MARK: Lines, ranges and pieces

    @Test("Statements’ lines count from the script’s first line, CRLF as one, and ranges hold exactly their text: catches errors pointing at the wrong line")
    func linesAndRanges() throws {
        let script = "\r\n-- one\r\nSELECT 1;\r\n\r\nSELECT\r\n  2;\nDELIMITER //\nSELECT 3//"
        let read = try MySQLScript(script)
        #expect(read.statements.map(\.startLine) == [3, 5, 8])
        for statement in read.statements { #expect(MySQLSyntaxTesting.text(statement.range, in: script) == statement.text) }
        let editor = MySQLSyntaxTesting.dialect.statements(in: script)
        #expect(editor.map(\.line) == [3, 5, 8] && editor.map(\.text) == read.statements.map(\.text))
        let emoji = "SELECT '😀';SELECT 2"
        #expect(try MySQLScript(emoji).statements.map(\.range) == [NSRange(location: 0, length: 11), NSRange(location: 12, length: 8)])
    }

    @Test("Reading part of a script keeps its ranges and lines and counts the DELIMITER commands before it: catches a selection inside DELIMITER // split at ;")
    func partOfAScript() throws {
        let script = "SELECT 0;\nDELIMITER //\nCREATE PROCEDURE p() BEGIN SELECT 1; END//\nSELECT 2//"
        let start = MySQLSyntaxTesting.offset(of: "CREATE", in: script)
        let read = try MySQLScript(script, range: NSRange(location: start, length: (script as NSString).length - start))
        #expect(read.statements.map(\.text) == ["CREATE PROCEDURE p() BEGIN SELECT 1; END", "SELECT 2"])
        #expect(read.statements.map(\.startLine) == [3, 4])
        #expect(read.statements.first?.range.location == start)
        let selection = MySQLSyntaxTesting.offset(of: "SELECT 1", in: script)
        let inner = try MySQLScript(script, range: NSRange(location: selection, length: 8))
        #expect(inner.statements.map(\.text) == ["SELECT 1"] && inner.statements.first?.startLine == 3)
    }

    @Test("A long script read in pieces, each started at a statement with its delimiter, splits as it does whole: catches a restore that loses DELIMITER between reads")
    func piecesOfALongScript() throws {
        let script = "SELECT 1;\nDELIMITER $$\nDROP PROCEDURE IF EXISTS p$$\nCREATE PROCEDURE p() BEGIN SELECT 2; END$$\nSELECT 3$$\nDELIMITER ;\nSELECT 4;\n"
        let whole = try MySQLScript(script).statements.map(\.text)
        let units = Array(script.utf16)
        for statement in try MySQLScript(script).statements {
            let rest = String(decoding: units[statement.range.location...], as: UTF16.self)
            let piece = try MySQLScript(rest, options: MySQLScriptOptions(delimiter: statement.delimiter)).statements.map(\.text)
            #expect(piece == Array(whole.suffix(piece.count)), "from \(statement.text)")
        }
    }

    // MARK: The dialect

    @Test("batches(in:) gives one batch per statement, delimiters off, and throws the script’s sentence: catches a script sent as one batch")
    func batches() throws {
        let dialect = MySQLSyntaxTesting.dialect
        let batches = try dialect.batches(in: "DELIMITER //\nSELECT 1//\nSELECT 2//\nDELIMITER ;\nSELECT 3;")
        #expect(batches.map(\.text) == ["SELECT 1", "SELECT 2", "SELECT 3"] && batches.map(\.startLine) == [2, 3, 5] && batches.allSatisfy { $0.repeatCount == 1 })
        #expect(throws: MySQLScriptError.self) { try dialect.batches(in: "source x.sql") }
        #expect(try dialect.batches(in: " \n").isEmpty)
    }

    @Test("The statement at the cursor: inside it, right after it on its line past its delimiter and a comment, or before it on its line: catches ⌘↩ running the wrong statement")
    func statementAtCursor() {
        let dialect = MySQLSyntaxTesting.dialect
        let script = "SELECT 1;  -- one\n\n  SELECT 2;\nDELIMITER //\nSELECT 3 //"
        func text(at marker: String, plus: Int = 0) -> String? {
            dialect.statement(at: MySQLSyntaxTesting.offset(of: marker, in: script) + plus, in: script)?.text
        }
        #expect(text(at: "SELECT 1", plus: 3) == "SELECT 1")
        #expect(text(at: "1;", plus: 1) == "SELECT 1")
        #expect(text(at: "1;", plus: 2) == "SELECT 1")
        #expect(text(at: "-- one", plus: 4) == "SELECT 1")
        #expect(text(at: "\n\n", plus: 1) == nil)
        #expect(text(at: "  SELECT 2") == "SELECT 2")
        #expect(text(at: "DELIMITER", plus: 3) == nil)
        #expect(text(at: "3 //", plus: 4) == "SELECT 3")
        #expect(dialect.batch(at: MySQLSyntaxTesting.offset(of: "2;", in: script), in: script)?.text == "SELECT 2")
        #expect(dialect.batch(at: MySQLSyntaxTesting.offset(of: "2;", in: script), in: script)?.startLine == 3)
        let read = try? MySQLScript(script)
        #expect(read?.statement(at: MySQLSyntaxTesting.offset(of: "-- one", in: script), in: script)?.text == "SELECT 1")
    }
}
