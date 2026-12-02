import Foundation
import PuggleDBKit

/// A script to start a console from, with `<name, type, default>` parameters to fill in (Specify Values).
nonisolated struct MySQLConsoleTemplate: Hashable, Sendable {
    var id: String
    var title: String
    var folder: String
    var summary: String
    var text: String
}

/// MySQL's templates: what people make most (databases, tables, indexes, views, procedures, functions, triggers,
/// events, accounts). Code objects are made for whoever runs them (`DEFINER = CURRENT_USER`), as the catalog's drafts
/// write them, and need no DELIMITER lines in a console.
nonisolated enum MySQLConsoleTemplates {
    /// The templates that work on a server (CHECK constraints from 8.0.16; every one before connecting).
    static func builtIn(server: MySQLServerInfo?) -> [MySQLConsoleTemplate] {
        all.filter { $0.id != "add-check" || server?.supportsCheckConstraints != false }
    }

    static let all: [MySQLConsoleTemplate] = [
        MySQLConsoleTemplate(id: "create-database", title: "Create Database", folder: "Database",
                             summary: "Makes a database that keeps text in UTF-8 (utf8mb4), compared without regard to case or accents.", text: """
            CREATE DATABASE <database_name, , sample_database>
                CHARACTER SET utf8mb4
                COLLATE utf8mb4_0900_ai_ci;
            """),
        MySQLConsoleTemplate(id: "create-table", title: "Create Table", folder: "Table",
                             summary: "Makes an InnoDB table with an AUTO_INCREMENT key, a text column and when each row was made.", text: """
            CREATE TABLE <table_name, , sample_table> (
                <key_column, , id> BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
                <column_name, , name> VARCHAR(<column_length, int, 100>) NOT NULL,
                created_at DATETIME(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
                PRIMARY KEY (<key_column, , id>)
            ) ENGINE = InnoDB;
            """),
        MySQLConsoleTemplate(id: "add-column", title: "Add Column", folder: "Table",
                             summary: "Adds a column at the end of a table (instantly, on MySQL 8.0.29 and later).", text: """
            ALTER TABLE <table_name, , sample_table>
                ADD COLUMN <column_name, , notes> <column_type, , VARCHAR(200)> NULL;
            """),
        MySQLConsoleTemplate(id: "add-check", title: "Add Check Constraint", folder: "Table",
                             summary: "Adds a CHECK constraint, which the server checks against every row first.", text: """
            ALTER TABLE <table_name, , sample_table>
                ADD CONSTRAINT <constraint_name, , sample_table_check> CHECK (<condition, , quantity BETWEEN 1 AND 100>);
            """),
        MySQLConsoleTemplate(id: "create-index", title: "Create Index", folder: "Index",
                             summary: "Makes an index on one column, in place, without locking the table.", text: """
            CREATE INDEX <index_name, , sample_index> ON <table_name, , sample_table> (<column_name, , name>)
                ALGORITHM = INPLACE LOCK = NONE;
            """),
        MySQLConsoleTemplate(id: "create-fulltext-index", title: "Create Full-Text Index", folder: "Index",
                             summary: "Makes a FULLTEXT index for MATCH … AGAINST searches.", text: """
            CREATE FULLTEXT INDEX <index_name, , sample_text_index> ON <table_name, , sample_table> (<column_name, , description>);
            """),
        MySQLConsoleTemplate(id: "create-view", title: "Create View", folder: "View",
                             summary: "Makes a view, run with its definer's privileges.", text: """
            CREATE DEFINER = CURRENT_USER SQL SECURITY DEFINER VIEW <view_name, , sample_view> AS
            SELECT <columns, , *>
            FROM <table_name, , sample_table>;
            """),
        MySQLConsoleTemplate(id: "create-procedure", title: "Create Procedure", folder: "Procedure",
                             summary: "Makes a procedure that takes a value and returns rows.", text: """
            CREATE DEFINER = CURRENT_USER PROCEDURE <procedure_name, , sample_procedure>(IN <parameter_name, , how_many> <parameter_type, , INT>)
            READS SQL DATA
            BEGIN
                SELECT *
                FROM <table_name, , sample_table>
                LIMIT <parameter_name, , how_many>;
            END;
            """),
        MySQLConsoleTemplate(id: "create-function", title: "Create Function", folder: "Function",
                             summary: "Makes a function that returns one value.", text: """
            CREATE DEFINER = CURRENT_USER FUNCTION <function_name, , sample_function>(<parameter_name, , amount> <parameter_type, , DECIMAL(10,2)>)
            RETURNS <return_type, , DECIMAL(10,2)>
            DETERMINISTIC NO SQL
            RETURN <parameter_name, , amount> * <factor, , 1.2>;
            """),
        MySQLConsoleTemplate(id: "create-trigger", title: "Create Trigger", folder: "Trigger",
                             summary: "Makes a trigger that sets a column before each row is changed.", text: """
            CREATE DEFINER = CURRENT_USER TRIGGER <trigger_name, , sample_table_before_update>
            BEFORE UPDATE ON <table_name, , sample_table>
            FOR EACH ROW
            SET NEW.<column_name, , updated_at> = CURRENT_TIMESTAMP(6);
            """),
        MySQLConsoleTemplate(id: "create-event", title: "Create Event", folder: "Event",
                             summary: "Makes an event that runs every day (the server's event scheduler must be on).", text: """
            CREATE DEFINER = CURRENT_USER EVENT <event_name, , sample_event>
            ON SCHEDULE EVERY 1 DAY STARTS CURRENT_TIMESTAMP + INTERVAL 1 HOUR
            ON COMPLETION PRESERVE
            ENABLE
            DO DELETE FROM <table_name, , sample_table> WHERE <column_name, , created_at> < CURRENT_TIMESTAMP - INTERVAL <days, int, 30> DAY;
            """),
        MySQLConsoleTemplate(id: "create-user", title: "Create User", folder: "Account",
                             summary: "Makes an account that signs in with a password, and lets it read one database.", text: """
            CREATE USER '<user_name, , sample_user>'@'<host, , %>' IDENTIFIED BY '<password, , >';
            GRANT SELECT ON <database_name, , sample_database>.* TO '<user_name, , sample_user>'@'<host, , %>';
            """),
    ]
}

/// A piece of SQL to insert, with `${1:default}` replacement points (`$0` is where the cursor ends, `$SELECTION` what was
/// selected).
nonisolated struct MySQLConsoleSnippet: Hashable, Sendable {
    var id: String
    var title: String
    var folder: String
    var shortcut: String
    var summary: String
    var surroundsSelection: Bool
    var body: String
}

/// MySQL's snippets, and how they're expanded.
nonisolated enum MySQLConsoleSnippets {
    static let builtIn: [MySQLConsoleSnippet] = [
        MySQLConsoleSnippet(id: "select", title: "SELECT", folder: "Queries", shortcut: "sel", summary: "Rows from a table, filtered and limited.",
                            surroundsSelection: false, body: "SELECT ${1:*}\nFROM ${2:table_name}\nWHERE ${3:condition}\nLIMIT ${4:100};$0"),
        MySQLConsoleSnippet(id: "insert", title: "INSERT", folder: "Changes", shortcut: "ins", summary: "A row added to a table.",
                            surroundsSelection: false, body: "INSERT INTO ${1:table_name} (${2:columns})\nVALUES (${3:values});$0"),
        MySQLConsoleSnippet(id: "update", title: "UPDATE", folder: "Changes", shortcut: "upd", summary: "Rows changed in a table.",
                            surroundsSelection: false, body: "UPDATE ${1:table_name}\nSET ${2:column} = ${3:value}\nWHERE ${4:condition};$0"),
        MySQLConsoleSnippet(id: "delete", title: "DELETE", folder: "Changes", shortcut: "del", summary: "Rows deleted from a table.",
                            surroundsSelection: false, body: "DELETE FROM ${1:table_name}\nWHERE ${2:condition};$0"),
        MySQLConsoleSnippet(id: "upsert", title: "INSERT … ON DUPLICATE KEY UPDATE", folder: "Changes", shortcut: "ups",
                            summary: "A row added, or changed when its key is there already.", surroundsSelection: false,
                            body: "INSERT INTO ${1:table_name} (${2:id}, ${3:column})\nVALUES (${4:1}, ${5:value}) AS new\nON DUPLICATE KEY UPDATE ${3:column} = new.${3:column};$0"),
        MySQLConsoleSnippet(id: "cte", title: "WITH … SELECT", folder: "Queries", shortcut: "cte", summary: "A named query used by the query after it.",
                            surroundsSelection: false, body: "WITH ${1:named} AS (\n    ${2:SELECT 1}\n)\nSELECT *\nFROM ${1:named};$0"),
        MySQLConsoleSnippet(id: "case", title: "CASE", folder: "Expressions", shortcut: "case", summary: "A value chosen by conditions.",
                            surroundsSelection: false, body: "CASE\n    WHEN ${1:condition} THEN ${2:value}\n    ELSE ${3:other_value}\nEND$0"),
        MySQLConsoleSnippet(id: "transaction", title: "Transaction", folder: "Transactions", shortcut: "tran",
                            summary: "The selection run in a transaction, committed at the end.", surroundsSelection: true,
                            body: "START TRANSACTION;\n$SELECTION\nCOMMIT;$0"),
        MySQLConsoleSnippet(id: "json-table", title: "JSON_TABLE", folder: "Expressions", shortcut: "jt",
                            summary: "A JSON array's elements as rows.", surroundsSelection: false,
                            body: "SELECT j.*\nFROM ${1:table_name},\n    JSON_TABLE(${2:json_column}, '$[*]' COLUMNS (\n        ${3:name} VARCHAR(100) PATH '$.${3:name}'\n    )) AS j;$0"),
    ]

    /// A snippet's body ready to insert: each new line indented as the line it goes into, the selection where
    /// `$SELECTION` is, and each `${n:default}` a replacement point (the same number in several places is one point).
    static func expand(_ body: String, selection: String, indentation: String) -> RelationalSnippetExpansion {
        var text = ""
        var length = 0
        var points: [Int: [NSRange]] = [:]
        var final: Int?
        func append(_ piece: String) {
            let indented = piece.replacingOccurrences(of: "\n", with: "\n" + indentation)
            text += indented
            length += (indented as NSString).length
        }
        var rest = Substring(body)
        while !rest.isEmpty {
            if rest.hasPrefix("$SELECTION") {
                append(selection)
                rest = rest.dropFirst("$SELECTION".count)
            } else if rest.hasPrefix("$0") {
                final = length
                rest = rest.dropFirst(2)
            } else if rest.hasPrefix("${"), let colon = rest.firstIndex(of: ":"), let close = rest[colon...].firstIndex(of: "}"),
                      let number = Int(rest[rest.index(rest.startIndex, offsetBy: 2)..<colon]) {
                let value = String(rest[rest.index(after: colon)..<close])
                let start = length
                append(value)
                points[number, default: []].append(NSRange(location: start, length: length - start))
                rest = rest[rest.index(after: close)...]
            } else {
                append(String(rest.first!))
                rest = rest.dropFirst()
            }
        }
        let placeholders = points.keys.sorted().compactMap { points[$0] }
        return RelationalSnippetExpansion(text: text, placeholders: placeholders, finalRange: NSRange(location: final ?? length, length: 0))
    }
}
