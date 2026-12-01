import Foundation

/// A piece of T-SQL to insert at the cursor, with replacement points to type over: a table, a TRY … CATCH, a cursor
/// loop, a MERGE…
///
/// Its body marks replacement points `${1:name}` (typed in order, the same number standing for the same text, the
/// default given once), the place the cursor ends `${0}` (or `${0:text}`, with text to type over), and, for a snippet
/// that surrounds the selection, `${SELECTED}`.
public struct SQLServerSnippet: Hashable, Sendable, Identifiable {
    /// A name for code, unique: `try-catch`.
    public var id: String
    /// What the picker shows: “TRY … CATCH”.
    public var title: String
    /// The folder it’s in: “Control of Flow”, “Table”.
    public var folder: String
    /// The few letters that call it up among completions: `trycatch`.
    public var shortcut: String
    /// One sentence about what it inserts.
    public var summary: String
    /// Its text, with replacement points.
    public var body: String

    /// Makes a snippet.
    public init(id: String, title: String, folder: String, shortcut: String, summary: String, body: String) {
        self.id = id
        self.title = title
        self.folder = folder
        self.shortcut = shortcut
        self.summary = summary
        self.body = body
    }

    /// Whether it wraps the selection rather than going in at the cursor.
    public var surroundsSelection: Bool { body.contains("${SELECTED}") }

    /// The text to insert, with its replacement points. Lines after the first get `indentation` (the indentation of the
    /// line it goes on); `selection` takes the place of `${SELECTED}`, its lines indented to match, or, when it’s empty,
    /// a replacement point holding `SELECT 1;`.
    public func expanded(selection: String = "", indentation: String = "") -> SQLServerSnippetExpansion {
        TSQLSnippetExpander(body: body, selection: selection, indentation: indentation).expand()
    }
}

/// A snippet ready to insert.
public struct SQLServerSnippetExpansion: Hashable, Sendable {
    /// The text to insert.
    public var text: String
    /// The replacement points in typing order (1, 2, …): the UTF-16 ranges in `text` of each place it’s written, the
    /// first being where the person types.
    public var placeholders: [[NSRange]]
    /// Where the cursor goes after the last replacement point: an empty range, or the range of `${0:text}`’s text.
    public var finalRange: NSRange

    /// Makes an expansion.
    public init(text: String, placeholders: [[NSRange]], finalRange: NSRange) {
        self.text = text
        self.placeholders = placeholders
        self.finalRange = finalRange
    }
}

/// The built-in snippets.
public enum SQLServerSnippets {
    /// A small set of snippets for what people write most, in folders.
    public static let builtIn: [SQLServerSnippet] = [
        SQLServerSnippet(id: "select", title: "SELECT", folder: "Query", shortcut: "sel", summary: "Reads the first rows of a table.", body: """
            SELECT TOP (${2:100}) ${3:*}
            FROM ${1:dbo.table_name};${0}
            """),
        SQLServerSnippet(id: "insert", title: "INSERT", folder: "Query", shortcut: "ins", summary: "Adds a row to a table.", body: """
            INSERT INTO ${1:dbo.table_name} (${2:column_name})
            VALUES (${3:N'value'});${0}
            """),
        SQLServerSnippet(id: "update", title: "UPDATE", folder: "Query", shortcut: "upd", summary: "Changes the rows a condition picks.", body: """
            UPDATE ${1:dbo.table_name}
            SET ${2:column_name} = ${3:N'value'}
            WHERE ${4:id = 1};${0}
            """),
        SQLServerSnippet(id: "delete", title: "DELETE", folder: "Query", shortcut: "del", summary: "Removes the rows a condition picks.", body: """
            DELETE FROM ${1:dbo.table_name}
            WHERE ${2:id = 1};${0}
            """),
        SQLServerSnippet(id: "paging", title: "Page of Rows", folder: "Query", shortcut: "page", summary: "Reads one page of rows with OFFSET and FETCH.", body: """
            SELECT ${3:*}
            FROM ${1:dbo.table_name}
            ORDER BY ${2:id}
            OFFSET ${4:0} ROWS FETCH NEXT ${5:50} ROWS ONLY;${0}
            """),
        SQLServerSnippet(id: "cte", title: "Common Table Expression", folder: "Query", shortcut: "cte", summary: "Names a query, then reads it.", body: """
            WITH ${1:recent} AS
            (
                SELECT ${2:*}
                FROM ${3:dbo.table_name}
            )
            SELECT *
            FROM ${1:recent};${0}
            """),
        SQLServerSnippet(id: "recursive-cte", title: "Recursive Common Table Expression", folder: "Query", shortcut: "rcte",
                         summary: "Walks a tree of rows from its roots down.", body: """
            WITH ${1:tree} AS
            (
                SELECT ${2:id}, ${3:parent_id}, 0 AS depth
                FROM ${4:dbo.table_name}
                WHERE ${3:parent_id} IS NULL
                UNION ALL
                SELECT child.${2:id}, child.${3:parent_id}, ${1:tree}.depth + 1
                FROM ${4:dbo.table_name} AS child
                JOIN ${1:tree} ON child.${3:parent_id} = ${1:tree}.${2:id}
            )
            SELECT *
            FROM ${1:tree}
            OPTION (MAXRECURSION ${5:100});${0}
            """),
        SQLServerSnippet(id: "merge", title: "MERGE (Upsert)", folder: "Query", shortcut: "merge",
                         summary: "Updates the rows that match and adds the ones that don’t.", body: """
            MERGE INTO ${1:dbo.target_table} AS tgt
            USING ${2:dbo.source_table} AS src
                ON tgt.${3:id} = src.${3:id}
            WHEN MATCHED THEN
                UPDATE SET tgt.${4:name} = src.${4:name}
            WHEN NOT MATCHED BY TARGET THEN
                INSERT (${3:id}, ${4:name}) VALUES (src.${3:id}, src.${4:name});${0}
            """),
        SQLServerSnippet(id: "exec-sql", title: "Run SQL with Parameters", folder: "Query", shortcut: "execsql",
                         summary: "Runs a statement through sp_executesql with a typed parameter.", body: """
            EXEC sys.sp_executesql
                N'${1:SELECT * FROM dbo.table_name WHERE id = @id}',
                N'@id int',
                @id = ${2:1};${0}
            """),
        SQLServerSnippet(id: "declare", title: "DECLARE", folder: "Variables", shortcut: "decl", summary: "Declares a variable with a value.", body: """
            DECLARE @${1:name} ${2:int} = ${3:0};${0}
            """),
        SQLServerSnippet(id: "table-variable", title: "Table Variable", folder: "Variables", shortcut: "tvar", summary: "Declares a table variable.", body: """
            DECLARE @${1:rows} TABLE
            (
                ${2:id} int NOT NULL PRIMARY KEY,
                ${3:name} nvarchar(${4:100}) NULL
            );${0}
            """),
        SQLServerSnippet(id: "temp-table", title: "Temporary Table", folder: "Table", shortcut: "temp", summary: "Makes a temporary table for this session.", body: """
            DROP TABLE IF EXISTS #${1:work};
            CREATE TABLE #${1:work}
            (
                ${2:id} int NOT NULL PRIMARY KEY,
                ${3:name} nvarchar(${4:100}) NULL
            );${0}
            """),
        SQLServerSnippet(id: "create-table", title: "Create Table", folder: "Table", shortcut: "ctable", summary: "Makes a table with an identity key.", body: """
            CREATE TABLE ${1:dbo}.${2:table_name}
            (
                ${3:id} int IDENTITY(1, 1) NOT NULL CONSTRAINT PK_${2:table_name} PRIMARY KEY,
                ${4:name} nvarchar(${5:100}) NOT NULL
            );${0}
            """),
        SQLServerSnippet(id: "add-column", title: "Add Column", folder: "Table", shortcut: "addcol", summary: "Adds a column to a table.", body: """
            ALTER TABLE ${1:dbo.table_name}
            ADD ${2:column_name} ${3:nvarchar(100)} NULL;${0}
            """),
        SQLServerSnippet(id: "add-foreign-key", title: "Add Foreign Key", folder: "Table", shortcut: "addfk", summary: "Makes a column refer to another table’s key.", body: """
            ALTER TABLE ${1:dbo.child_table}
            ADD CONSTRAINT ${2:FK_child_parent} FOREIGN KEY (${3:parent_id})
                REFERENCES ${4:dbo.parent_table} (${5:id});${0}
            """),
        SQLServerSnippet(id: "add-check", title: "Add Check Constraint", folder: "Table", shortcut: "addck", summary: "Makes every row meet a condition.", body: """
            ALTER TABLE ${1:dbo.table_name}
            ADD CONSTRAINT ${2:CK_table_rule} CHECK (${3:quantity >= 0});${0}
            """),
        SQLServerSnippet(id: "add-default", title: "Add Default", folder: "Table", shortcut: "adddf", summary: "Gives a column a default value.", body: """
            ALTER TABLE ${1:dbo.table_name}
            ADD CONSTRAINT ${2:DF_table_column} DEFAULT (${3:0}) FOR ${4:column_name};${0}
            """),
        SQLServerSnippet(id: "drop-if-exists", title: "Drop If It Exists", folder: "Table", shortcut: "dropx", summary: "Drops a table that may not be there.", body: """
            DROP TABLE IF EXISTS ${1:dbo.table_name};${0}
            """),
        SQLServerSnippet(id: "create-index", title: "Create Index", folder: "Index", shortcut: "cindex", summary: "Adds a nonclustered index.", body: """
            CREATE NONCLUSTERED INDEX ${1:IX_table_column}
            ON ${2:dbo.table_name} (${3:column_name})${4: INCLUDE (other_column)};${0}
            """),
        SQLServerSnippet(id: "create-procedure", title: "Create Procedure", folder: "Programmability", shortcut: "cproc",
                         summary: "Makes (or changes) a procedure.", body: """
            CREATE OR ALTER PROCEDURE ${1:dbo}.${2:procedure_name}
                @${3:id} ${4:int}
            AS
            BEGIN
                SET NOCOUNT ON;

                SELECT @${3:id} AS ${3:id};${0}
            END;
            """),
        SQLServerSnippet(id: "create-function", title: "Create Function", folder: "Programmability", shortcut: "cfunc",
                         summary: "Makes (or changes) a function that returns one value.", body: """
            CREATE OR ALTER FUNCTION ${1:dbo}.${2:function_name}
            (
                @${3:value} ${4:int}
            )
            RETURNS ${5:int}
            AS
            BEGIN
                RETURN @${3:value};${0}
            END;
            """),
        SQLServerSnippet(id: "create-view", title: "Create View", folder: "Programmability", shortcut: "cview", summary: "Makes (or changes) a view.", body: """
            CREATE OR ALTER VIEW ${1:dbo}.${2:view_name}
            AS
            SELECT ${3:*}
            FROM ${4:dbo.table_name};${0}
            """),
        SQLServerSnippet(id: "create-trigger", title: "Create Trigger", folder: "Programmability", shortcut: "ctrig",
                         summary: "Makes (or changes) a trigger on a table’s changes.", body: """
            CREATE OR ALTER TRIGGER ${1:dbo}.${2:trigger_name}
            ON ${3:dbo.table_name}
            AFTER ${4:INSERT, UPDATE}
            AS
            BEGIN
                SET NOCOUNT ON;
                IF NOT EXISTS (SELECT 1 FROM inserted)
                    RETURN;

                DECLARE @rows int = (SELECT COUNT(*) FROM inserted);
                PRINT CONCAT(N'Rows changed: ', @rows);${0}
            END;
            """),
        SQLServerSnippet(id: "try-catch", title: "TRY … CATCH", folder: "Control of Flow", shortcut: "trycatch",
                         summary: "Runs statements and handles an error they raise.", body: """
            BEGIN TRY
                ${SELECTED}
            END TRY
            BEGIN CATCH
                ${1:THROW;}${0}
            END CATCH;
            """),
        SQLServerSnippet(id: "transaction", title: "Transaction", folder: "Control of Flow", shortcut: "tran",
                         summary: "Runs statements in a transaction that’s rolled back if any of them fails.", body: """
            BEGIN TRY
                BEGIN TRANSACTION;

                ${SELECTED}

                COMMIT TRANSACTION;
            END TRY
            BEGIN CATCH
                IF XACT_STATE() <> 0
                    ROLLBACK TRANSACTION;
                THROW;
            END CATCH;${0}
            """),
        SQLServerSnippet(id: "begin-end", title: "BEGIN … END", folder: "Control of Flow", shortcut: "begin", summary: "Groups statements in a block.", body: """
            BEGIN
                ${SELECTED}
            END;${0}
            """),
        SQLServerSnippet(id: "if", title: "IF", folder: "Control of Flow", shortcut: "if", summary: "Runs statements when a condition holds.", body: """
            IF ${1:1 = 1}
            BEGIN
                ${SELECTED}
            END;${0}
            """),
        SQLServerSnippet(id: "if-exists", title: "IF EXISTS", folder: "Control of Flow", shortcut: "ifex", summary: "Runs statements when a query finds a row.", body: """
            IF EXISTS (SELECT 1 FROM ${1:dbo.table_name} WHERE ${2:id = 1})
            BEGIN
                ${SELECTED}
            END;${0}
            """),
        SQLServerSnippet(id: "while", title: "WHILE", folder: "Control of Flow", shortcut: "while", summary: "Repeats statements while a condition holds.", body: """
            DECLARE @${1:i} int = 0;

            WHILE @${1:i} < ${2:10}
            BEGIN
                SET @${1:i} += 1;
                ${SELECTED}
            END;${0}
            """),
        SQLServerSnippet(id: "cursor-loop", title: "Cursor Loop", folder: "Control of Flow", shortcut: "cursor", summary: "Goes through a query’s rows one at a time.", body: """
            DECLARE @${1:id} ${2:int};

            DECLARE ${3:row_cursor} CURSOR LOCAL FAST_FORWARD FOR
                SELECT ${4:id} FROM ${5:dbo.table_name};

            OPEN ${3:row_cursor};
            FETCH NEXT FROM ${3:row_cursor} INTO @${1:id};

            WHILE @@FETCH_STATUS = 0
            BEGIN
                PRINT @${1:id};${0}
                FETCH NEXT FROM ${3:row_cursor} INTO @${1:id};
            END;

            CLOSE ${3:row_cursor};
            DEALLOCATE ${3:row_cursor};
            """),
        SQLServerSnippet(id: "throw", title: "THROW", folder: "Control of Flow", shortcut: "throw", summary: "Raises an error that stops the batch.", body: """
            THROW ${1:50000}, N'${2:Something went wrong.}', ${3:1};${0}
            """),
    ]
}

// MARK: Expanding

/// Turns a snippet’s body into text and replacement points: the work behind `SQLServerSnippet.expanded`.
struct TSQLSnippetExpander {
    let body: String
    let selection: String
    let indentation: String

    func expand() -> SQLServerSnippetExpansion {
        var output: [UInt16] = []
        var defaults: [Int: [UInt16]] = [:]
        var ranges: [Int: [NSRange]] = [:]
        var finalRange: NSRange?
        let units = Array(body.utf16)
        // The number a `${SELECTED}` without a selection gets: after every other point.
        let selectedNumber = (Self.numbers(in: body).max() ?? 0) + 1
        var lineIndent: [UInt16] = []
        var atLineStart = true
        var index = 0
        func append(_ text: [UInt16]) {
            for unit in text {
                output.append(unit)
                if unit == 0x0A {
                    output += Array(indentation.utf16)
                    lineIndent = []
                    atLineStart = true
                } else if atLineStart, unit == 0x20 || unit == 0x09 {
                    lineIndent.append(unit)
                } else {
                    atLineStart = false
                }
            }
        }
        while index < units.count {
            guard units[index] == 0x24, index + 1 < units.count, units[index + 1] == 0x7B, let close = units[(index + 2)...].firstIndex(of: 0x7D) else {
                append([units[index]])
                index += 1
                continue
            }
            let inside = String(decoding: units[(index + 2)..<close], as: UTF16.self)
            index = close + 1
            if inside == "SELECTED" {
                if selection.isEmpty {
                    let start = output.count
                    append(Array("SELECT 1;".utf16))
                    ranges[selectedNumber, default: []].append(NSRange(location: start, length: output.count - start))
                } else {
                    // The selection’s later lines line up with where it starts.
                    let prefix = lineIndent
                    var lines = selection.utf16.split(separator: 0x0A, omittingEmptySubsequences: false).map(Array.init)
                    while lines.count > 1, lines.last?.allSatisfy({ $0 == 0x20 || $0 == 0x09 || $0 == 0x0D }) == true { lines.removeLast() }
                    for (number, line) in lines.enumerated() {
                        if number > 0 { append([0x0A] + prefix) }
                        append(line)
                    }
                }
                continue
            }
            let parts = inside.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard let number = Int(parts[0]) else {
                append(Array(("${" + inside + "}").utf16))
                continue
            }
            let given = parts.count > 1 ? Array(parts[1].utf16) : nil
            if let given, defaults[number] == nil { defaults[number] = given }
            let text = given ?? defaults[number] ?? []
            let start = output.count
            append(text)
            let range = NSRange(location: start, length: output.count - start)
            if number == 0 {
                finalRange = range
            } else {
                ranges[number, default: []].append(range)
            }
        }
        let placeholders = ranges.keys.sorted().compactMap { ranges[$0] }
        return SQLServerSnippetExpansion(text: String(decoding: output, as: UTF16.self), placeholders: placeholders,
                                         finalRange: finalRange ?? NSRange(location: output.count, length: 0))
    }

    /// The replacement point numbers a body uses.
    private static func numbers(in body: String) -> [Int] {
        var numbers: [Int] = []
        var rest = Substring(body)
        while let open = rest.range(of: "${") {
            let after = rest[open.upperBound...]
            let digits = after.prefix(while: \.isNumber)
            if let number = Int(digits) { numbers.append(number) }
            rest = after
        }
        return numbers
    }
}
