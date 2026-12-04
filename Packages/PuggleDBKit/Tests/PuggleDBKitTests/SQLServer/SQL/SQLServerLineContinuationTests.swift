import Foundation
import Testing
@testable import PuggleDBKit

/// Texts with a backslash right before a line break, written as T-SQL literals everywhere PuggleDB writes them, and
/// read back as the server reads them: inside a string, a backslash followed by a line break joins the two lines, and
/// both go.
@Suite("SQL Server literals and line continuations", .timeLimit(.minutes(1)))
struct SQLServerLineContinuationTests {
    private typealias Marks = SQLServerJoinedMarks

    /// Texts a backslash before a line break would lose characters of, and one whose backslash a mark keeps apart.
    private static let texts = ["C:\\dir\\\nnext", "a\\\r\nb", "a\\\rb", "\\\n", "\\\\\n\\\n", "it's\\\n'quoted'", "x\\" + Marks.accent + "\ny", "a\u{0}b"]

    /// Every place that writes text as a literal, by name.
    private static let writers: [(place: String, write: @Sendable (String) -> String)] = [
        ("editor", { TSQLText.stringLiteral($0) }), ("editor’s code page text", { TSQLText.stringLiteral($0, national: false) }),
        ("dialect", { SyntaxTesting.dialect.stringLiteral($0) }),
        ("typed", { SyntaxTesting.dialect.typedLiteral($0, type: RelationalColumnType(name: "nvarchar(max)", category: .text)) }),
        ("queries", SQLServerQueryText.unicodeLiteral), ("queries’ code page text", SQLServerQueryText.asciiLiteral),
        ("catalog", { SQLServerCatalogText.literal($0) }), ("scripts", { SQLServerScriptText.literal($0) }), ("tools", { AdminDataSQL.literal($0) }),
        ("administration", { SQLServerServerAdmin.literal($0) }), ("transfers", SQLServerTransferSQL.literal),
        ("INSERT exports", { SQLServerInsertStatements.literal($0, type: RelationalColumnType(name: "nvarchar(400)", category: .text)) }),
        ("INSERT exports of varchar", { SQLServerInsertStatements.literal($0, type: RelationalColumnType(name: "varchar(400)", category: .text)) }),
        ("filters on varchar keys", { SQLServerRowChangeStatements.Values.literal($0, type: RelationalColumnType(name: "varchar(40)", category: .text), comparing: true) }),
    ]

    @Test("Every literal PuggleDB writes keeps a backslash before a line break, read back as the server reads it: catches C:\\dir\\ and the next line run together in an export, a copy or a filter")
    func backslashBeforeLineBreak() {
        for (place, write) in Self.writers {
            for text in Self.texts {
                #expect(Marks.scalars(TSQLStringReading.serverValue(write(text))) == Marks.scalars(text), "\(place): \(text.debugDescription) is \(write(text).debugDescription)")
            }
        }
    }

    @Test("A long text split at a backslash before a line break keeps every character, past 4,000: catches the joined pieces cut at 4,000 characters")
    func longSplitText() {
        let text = String(repeating: "x", count: 3_000) + "\\\n" + String(repeating: "y", count: 3_000)
        for (place, write) in Self.writers {
            #expect(TSQLStringReading.serverValue(write(text))?.utf16.count == text.utf16.count, "\(place)")
        }
        // A text that needs no split stays one literal, as before.
        #expect(TSQLText.stringLiteral("C:\\dir\\") == "N'C:\\dir\\'" && SQLServerQueryText.unicodeLiteral("it's\nok") == "N'it''s\nok'")
    }

    @Test("A description with a backslash before a line break is set through a variable, which a procedure’s argument may be: catches a property saved without its backslash, or a statement the server refuses")
    func propertyValues() throws {
        let value = "Files land in C:\\drop\\\nevery night."
        let statement = try SQLServerExtendedProperties.statement(to: value, on: .database("shop"))
        let declaration = try #require(statement.components(separatedBy: "\n").first)
        #expect(declaration.hasPrefix("DECLARE @value sql_variant = ") && declaration.hasSuffix(";"))
        let expression = String(declaration.dropFirst("DECLARE @value sql_variant = ".count).dropLast())
        #expect(Marks.scalars(TSQLStringReading.serverValue(expression)) == Marks.scalars(value))
        #expect(statement.contains("EXEC sys.sp_updateextendedproperty @name = N'MS_Description', @value = @value"))
        #expect(statement.contains("EXEC sys.sp_addextendedproperty @name = N'MS_Description', @value = @value"))
        // Other values are written in place, as before.
        let plain = try SQLServerExtendedProperties.statement(to: "Orders by day.", on: .database("shop"))
        #expect(!plain.contains("DECLARE") && plain.contains("@value = N'Orders by day.'"))
    }

    @Test("A procedure’s text argument with a backslash before a line break goes through a variable of its own, since an argument can’t be an expression: catches a job step’s command saved without its backslash, or a call the server refuses")
    func procedureArguments() {
        let command = "copy *.bak C:\\backups\\\ndir C:\\backups"
        let call = AdminDataSQL.exec("msdb.dbo.sp_update_jobstep", [("step_id", .number(1)), ("command", .text(command))])
        #expect(TSQLStringReading.declared(in: call) == ["@text1": command], "\(call.debugDescription)")
        #expect(call.hasSuffix("\nEXEC msdb.dbo.sp_update_jobstep @step_id = 1, @command = @text1;"), "\(call.debugDescription)")
        // A job’s batch declares one for each step that needs it.
        let other = "PRINT 'a\\\r\nb';"
        let draft = SQLServerAgentJobDraft(name: "Copy", description: "", steps: [
            SQLServerAgentStep(id: 1, name: "One", command: command), SQLServerAgentStep(id: 2, name: "Two", command: other),
        ])
        let batch = SQLServerAgentStatements.createJob(draft)
        #expect(TSQLStringReading.declared(in: batch) == ["@text1": command, "@text2": other], "\(batch.debugDescription)")
        #expect(batch.contains("@command = @text1,") && batch.contains("@command = @text2,"), "\(batch.debugDescription)")
        // Text that needs no joining is written in place, as before.
        #expect(AdminDataSQL.exec("msdb.dbo.sp_delete_alert", [("name", .text("Disk full"))]) == "EXEC msdb.dbo.sp_delete_alert @name = N'Disk full';")
    }

    @Test("The reading the tests use is the server’s: a backslash before a line break joins the lines in a literal, and joined pieces past 4,000 characters are cut: catches a test that can’t see the bug")
    func serverReading() {
        #expect(TSQLStringReading.serverValue("N'a\\\nb'") == "ab" && TSQLStringReading.serverValue("N'a\\\r\nb'") == "ab")
        #expect(TSQLStringReading.serverValue("N'a\\' + NCHAR(10) + N'b'") == "a\\\nb" && TSQLStringReading.serverValue("'it''s'") == "it's")
        #expect(TSQLStringReading.serverValue("N'" + String(repeating: "x", count: 3_000) + "' + N'" + String(repeating: "y", count: 3_000) + "'")?.utf16.count == 4_000)
        #expect(TSQLStringReading.serverValue("N'a' b") == nil && TSQLStringReading.serverValue("N'a") == nil)
    }
}

/// What SQL Server makes of a string expression PuggleDB writes, one UTF-16 unit after another: string literals (`N'…'`
/// or `'…'`, a doubled quote standing for one, and a backslash right before a line break joining the lines, so both go),
/// `NCHAR(n)` and `CHAR(n)`, and `CAST(… AS nvarchar(max))` or `varchar(max)`, joined with ` + `. Joined pieces of which
/// none is a max type are cut at 4,000 UTF-16 units once one is Unicode (8,000 otherwise), as the server cuts them.
enum TSQLStringReading {
    /// The text an expression stands for; nil when it’s something else, or when anything follows it.
    static func serverValue(_ sql: String) -> String? {
        var units = Array(sql.utf16)[...]
        guard let value = expression(&units), units.isEmpty else { return nil }
        return String(decoding: value.units, as: UTF16.self)
    }

    /// The text an expression at the start of `sql` stands for, and what follows it; nil when `sql` doesn’t start with one.
    static func leadingValue(_ sql: String) -> (value: String, rest: String)? {
        var units = Array(sql.utf16)[...]
        guard let value = expression(&units) else { return nil }
        return (String(decoding: value.units, as: UTF16.self), String(decoding: units, as: UTF16.self))
    }

    /// The `@textN` variables a batch declares (`DECLARE @text1 nvarchar(4000) = …;`, or `nvarchar(max)`), by name, each
    /// with its value read as the server reads it. Other DECLAREs, a parameter’s named `@text1 int` among them, are
    /// passed over.
    static func declared(in batch: String) -> [String: String] {
        var found: [String: String] = [:]
        var rest = Substring(batch)
        while let start = rest.range(of: "DECLARE @text") {
            var after = rest[start.upperBound...]
            let digits = after.prefix { $0.isASCII && $0.isNumber }
            after = after.dropFirst(digits.count)
            rest = after
            let types = [" nvarchar(4000) = ", " nvarchar(max) = "]
            guard !digits.isEmpty, let type = types.first(where: { after.hasPrefix($0) }),
                  let (value, tail) = leadingValue(String(after.dropFirst(type.count))), tail.hasPrefix(";") else { continue }
            found["@text" + digits] = value
            rest = Substring(tail)
        }
        return found
    }

    /// A value as the server types it: its text, whether it’s Unicode, and whether it’s a max type.
    private struct Value {
        var units: [UInt16]
        var isUnicode: Bool
        var isMax: Bool
    }

    private static func expression(_ units: inout ArraySlice<UInt16>) -> Value? {
        guard var value = term(&units) else { return nil }
        let plus = Array(" + ".utf16)
        while units.starts(with: plus) {
            units.removeFirst(plus.count)
            guard let next = term(&units) else { return nil }
            value.units += next.units
            value.isUnicode = value.isUnicode || next.isUnicode
            value.isMax = value.isMax || next.isMax
            let limit = value.isUnicode ? 4_000 : 8_000
            if !value.isMax, value.units.count > limit { value.units = Array(value.units.prefix(limit)) }
        }
        return value
    }

    private static func term(_ units: inout ArraySlice<UInt16>) -> Value? {
        func take(_ text: String) -> Bool {
            let wanted = Array(text.utf16)
            guard units.starts(with: wanted) else { return false }
            units.removeFirst(wanted.count)
            return true
        }
        if take("CAST(") {
            guard var inner = expression(&units) else { return nil }
            if take(" AS nvarchar(max))") {
                inner.isUnicode = true
            } else if !take(" AS varchar(max))") {
                return nil
            }
            inner.isMax = true
            return inner
        }
        for (function, isUnicode) in [("NCHAR(", true), ("CHAR(", false)] where take(function) {
            let digits = units.prefix { (0x30...0x39).contains($0) }
            guard !digits.isEmpty, let code = UInt16(String(decoding: digits, as: UTF16.self)) else { return nil }
            units.removeFirst(digits.count)
            guard take(")") else { return nil }
            return Value(units: [code], isUnicode: isUnicode, isMax: false)
        }
        let isUnicode = take("N")
        guard take("'") else { return nil }
        var text: [UInt16] = []
        while let unit = units.popFirst() {
            if unit == 0x27 {
                guard units.first == 0x27 else {
                    return Value(units: text, isUnicode: isUnicode, isMax: text.count > (isUnicode ? 4_000 : 8_000))
                }
                units.removeFirst()
            } else if unit == 0x5C, units.first == 0x0A || units.first == 0x0D {
                // A line continuation: the backslash and the line break (LF, CR LF or CR) go.
                if units.popFirst() == 0x0D, units.first == 0x0A { units.removeFirst() }
                continue
            }
            text.append(unit)
        }
        return nil
    }
}
