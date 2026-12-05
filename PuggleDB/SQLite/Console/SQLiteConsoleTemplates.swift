import Foundation
import PuggleDBKit

extension SQLiteWindowController {
    /// The shared console commands SQLite has no use for: batches, script commands, client statistics, Check Syntax and
    /// session options.
    static var sqliteConsoleUnusedCommands: Set<Selector> {
        [#selector(runBatch(_:)), #selector(toggleScriptCommands(_:)), #selector(toggleClientStatistics(_:)), #selector(resetClientStatistics(_:)),
         #selector(checkSyntax(_:)), #selector(showSessionOptions(_:))]
    }
}

/// A snippet a SQLite console inserts: its body with `${n:default}` points to fill in and `$SELECTION` for what was
/// selected.
nonisolated struct SQLiteConsoleSnippet: Sendable {
    let id: String
    let title: String
    let folder: String
    let shortcut: String
    let summary: String
    let surroundsSelection: Bool
    let body: String
}

/// SQLite's templates (New Console from Template) and snippets, in SQLite's SQL.
nonisolated enum SQLiteConsoleTemplates {
    static let builtIn: [RelationalConsoleTemplate] = [
        RelationalConsoleTemplate(id: "sqlite.table", title: "Create Table", folder: "Tables", summary: "A STRICT table, whose columns keep the types they’re declared with.",
                                  text: "CREATE TABLE <table_name, , orders> (\n    id INTEGER PRIMARY KEY,\n    <column_name, , name> TEXT NOT NULL,\n"
                                      + "    created_at TEXT NOT NULL DEFAULT (datetime('now'))\n) STRICT;\n"),
        RelationalConsoleTemplate(id: "sqlite.table.withoutRowid", title: "Create Table WITHOUT ROWID", folder: "Tables",
                                  summary: "A table stored by its primary key, with no rowid of its own.",
                                  text: "CREATE TABLE <table_name, , settings> (\n    <key_column, , key> TEXT PRIMARY KEY,\n    <value_column, , value> TEXT\n) WITHOUT ROWID;\n"),
        RelationalConsoleTemplate(id: "sqlite.index", title: "Create Index", folder: "Indexes", summary: "An index on a table’s columns.",
                                  text: "CREATE INDEX <index_name, , idx_orders_customer> ON <table_name, , orders> (<column_name, , customer_id>);\n"),
        RelationalConsoleTemplate(id: "sqlite.index.partial", title: "Create Partial Index", folder: "Indexes", summary: "An index on the rows a condition picks.",
                                  text: "CREATE INDEX <index_name, , idx_orders_open> ON <table_name, , orders> (<column_name, , placed_at>)\nWHERE <condition, , status = 'open'>;\n"),
        RelationalConsoleTemplate(id: "sqlite.view", title: "Create View", folder: "Views", summary: "A query saved under a name.",
                                  text: "CREATE VIEW <view_name, , open_orders> AS\nSELECT *\nFROM <table_name, , orders>\nWHERE <condition, , status = 'open'>;\n"),
        RelationalConsoleTemplate(id: "sqlite.trigger", title: "Create Trigger", folder: "Triggers", summary: "Statements run as a table’s rows change.",
                                  text: "CREATE TRIGGER <trigger_name, , orders_touch> AFTER UPDATE ON <table_name, , orders>\nFOR EACH ROW\nBEGIN\n"
                                      + "    UPDATE <table_name, , orders> SET updated_at = datetime('now') WHERE id = NEW.id;\nEND;\n"),
        RelationalConsoleTemplate(id: "sqlite.fts5", title: "Create Full-Text Table", folder: "Virtual Tables", summary: "An FTS5 table for searching words.",
                                  text: "CREATE VIRTUAL TABLE <table_name, , notes_search> USING fts5(<columns, , title, body>);\n"),
        RelationalConsoleTemplate(id: "sqlite.rtree", title: "Create R*Tree Table", folder: "Virtual Tables", summary: "An R*Tree table for ranges and boxes.",
                                  text: "CREATE VIRTUAL TABLE <table_name, , places_box> USING rtree(id, min_x, max_x, min_y, max_y);\n"),
        RelationalConsoleTemplate(id: "sqlite.upsert", title: "Insert or Update", folder: "Changes", summary: "A row added, or changed when its key is there already.",
                                  text: "INSERT INTO <table_name, , settings> (<key_column, , key>, <value_column, , value>)\nVALUES (<key, , 'theme'>, <value, , 'dark'>)\n"
                                      + "ON CONFLICT (<key_column, , key>) DO UPDATE SET <value_column, , value> = excluded.<value_column, , value>;\n"),
        RelationalConsoleTemplate(id: "sqlite.json", title: "Rows from a JSON Array", folder: "Queries", summary: "A JSON array’s elements as rows (json_each).",
                                  text: "SELECT value\nFROM json_each(<json, , '[1, 2, 3]'>);\n"),
    ]

    static let snippets: [SQLiteConsoleSnippet] = [
        SQLiteConsoleSnippet(id: "select", title: "SELECT", folder: "Queries", shortcut: "sel", summary: "Rows from a table, filtered and limited.",
                             surroundsSelection: false, body: "SELECT ${1:*}\nFROM ${2:table_name}\nWHERE ${3:condition}\nLIMIT ${4:100};$0"),
        SQLiteConsoleSnippet(id: "insert", title: "INSERT", folder: "Changes", shortcut: "ins", summary: "A row added to a table.",
                             surroundsSelection: false, body: "INSERT INTO ${1:table_name} (${2:columns})\nVALUES (${3:values});$0"),
        SQLiteConsoleSnippet(id: "update", title: "UPDATE", folder: "Changes", shortcut: "upd", summary: "Rows changed in a table.",
                             surroundsSelection: false, body: "UPDATE ${1:table_name}\nSET ${2:column} = ${3:value}\nWHERE ${4:condition};$0"),
        SQLiteConsoleSnippet(id: "delete", title: "DELETE", folder: "Changes", shortcut: "del", summary: "Rows deleted from a table.",
                             surroundsSelection: false, body: "DELETE FROM ${1:table_name}\nWHERE ${2:condition};$0"),
        SQLiteConsoleSnippet(id: "upsert", title: "INSERT … ON CONFLICT", folder: "Changes", shortcut: "ups",
                             summary: "A row added, or changed when its key is there already.", surroundsSelection: false,
                             body: "INSERT INTO ${1:table_name} (${2:id}, ${3:column})\nVALUES (${4:1}, ${5:value})\nON CONFLICT (${2:id}) DO UPDATE SET ${3:column} = excluded.${3:column};$0"),
        SQLiteConsoleSnippet(id: "returning", title: "… RETURNING", folder: "Changes", shortcut: "ret", summary: "The rows a change made, as it made them.",
                             surroundsSelection: false, body: "INSERT INTO ${1:table_name} (${2:column})\nVALUES (${3:value})\nRETURNING *;$0"),
        SQLiteConsoleSnippet(id: "cte", title: "WITH … SELECT", folder: "Queries", shortcut: "cte", summary: "A named query used by the query after it.",
                             surroundsSelection: false, body: "WITH ${1:named} AS (\n    ${2:SELECT 1}\n)\nSELECT *\nFROM ${1:named};$0"),
        SQLiteConsoleSnippet(id: "case", title: "CASE", folder: "Expressions", shortcut: "case", summary: "A value chosen by conditions.",
                             surroundsSelection: false, body: "CASE\n    WHEN ${1:condition} THEN ${2:value}\n    ELSE ${3:other_value}\nEND$0"),
        SQLiteConsoleSnippet(id: "transaction", title: "Transaction", folder: "Transactions", shortcut: "tran",
                             summary: "The selection run in a transaction, committed at the end.", surroundsSelection: true,
                             body: "BEGIN IMMEDIATE;\n$SELECTION\nCOMMIT;$0"),
        SQLiteConsoleSnippet(id: "json-each", title: "json_each", folder: "Expressions", shortcut: "je", summary: "A JSON array's elements as rows.",
                             surroundsSelection: false, body: "SELECT j.value\nFROM ${1:table_name}, json_each(${1:table_name}.${2:json_column}) AS j;$0"),
    ]
}
