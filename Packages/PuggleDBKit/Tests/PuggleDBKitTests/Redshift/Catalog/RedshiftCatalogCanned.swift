import Foundation
@testable import PuggleDBKit

/// A Redshift session answered from canned replies, exactly as sent, in any database; anything else is refused as
/// Redshift refuses a statement it can't run.
enum RedshiftCatalogCanned {
    static func session(_ replies: [String: [RelationalEvent]], defaultDatabase: String = "dev") -> ScriptedRelationalSession {
        ScriptedRelationalSession(kind: .redshift, dialect: RedshiftDialect(), serverDescription: "Amazon Redshift 1.0.77467",
                                  serverVersion: "1.0.77467", user: "awsuser", defaultDatabase: defaultDatabase, databases: []) { sql, _, _ in
            replies[sql] ?? [.message(error("syntax error at or near \"\(sql.prefix(12))\""))]
        }
    }

    /// A session whose replies depend on the database the statement runs in: `replies[database][sql]`.
    static func session(byDatabase replies: [String: [String: [RelationalEvent]]], defaultDatabase: String = "dev") -> ScriptedRelationalSession {
        ScriptedRelationalSession(kind: .redshift, dialect: RedshiftDialect(), serverDescription: "Amazon Redshift 1.0.77467",
                                  serverVersion: "1.0.77467", user: "awsuser", defaultDatabase: defaultDatabase, databases: []) { sql, _, database in
            replies[database]?[sql] ?? [.message(error("syntax error at or near \"\(sql.prefix(12))\""))]
        }
    }

    static func error(_ text: String, code: String = "42601") -> RelationalMessage {
        RelationalMessage(severity: .error, code: code, message: text)
    }

    static func warning(_ text: String) -> RelationalMessage {
        RelationalMessage(severity: .warning, code: "01000", message: text)
    }

    /// A result: its columns, and rows of values by column (missing ones NULL).
    static func show(_ columns: [String], _ rows: [[String: String]]) -> [RelationalEvent] {
        Scripted.resultSet(columns, rows.map { row in columns.map { row[$0] } })
    }

    /// A one-column result, as SHOW TABLE and SHOW VIEW give their statement.
    static func text(_ header: String, _ text: String) -> [RelationalEvent] {
        Scripted.resultSet([header], [[text]])
    }

    static let databaseColumns = ["database_name", "database_owner", "database_type", "database_acl", "parameters", "database_isolation_level"]
    static let schemaColumns = ["database_name", "schema_name", "schema_owner", "schema_type", "schema_acl", "source_database", "schema_option"]
    static let tableColumns = ["database_name", "schema_name", "table_name", "table_type", "table_acl", "remarks", "owner", "last_altered_time",
                               "last_modified_time", "dist_style", "table_subtype"]
    static let columnColumns = ["database_name", "schema_name", "table_name", "column_name", "ordinal_position", "column_default", "is_nullable",
                                "data_type", "character_maximum_length", "numeric_precision", "numeric_scale", "remarks", "sort_key_type", "sort_key",
                                "dist_key", "encoding", "collation"]
    static let primaryKeyColumns = ["database_name", "schema_name", "table_name", "pk_name", "column_name", "key_seq"]
    static let foreignKeyColumns = ["pk_database_name", "pk_schema_name", "pk_table_name", "pk_column_name", "fk_database_name", "fk_schema_name",
                                    "fk_table_name", "fk_column_name", "key_seq", "fk_name", "pk_name", "update_rule", "delete_rule", "deferrability"]
    static let functionColumns = ["database_name", "schema_name", "function_name", "number_of_arguments", "argument_list", "return_type", "remarks"]
    static let procedureColumns = ["database_name", "schema_name", "procedure_name", "number_of_arguments", "argument_list", "return_type", "remarks"]
    static let materializedViewColumns = ["database_name", "schema_name", "user_name", "name", "is_stale", "state", "autorewrite", "autorefresh",
                                          "autorefresh_interval", "has_default_autorefresh_interval"]

    static func table(_ name: String, type: String = "TABLE", subtype: String = "REGULAR TABLE", schema: String = "public",
                      _ extra: [String: String] = [:]) -> [String: String] {
        ["database_name": "dev", "schema_name": schema, "table_name": name, "table_type": type, "table_subtype": subtype, "owner": "awsuser"]
            .merging(extra) { _, new in new }
    }

    static func column(_ name: String, _ position: Int, _ type: String, _ extra: [String: String] = [:]) -> [String: String] {
        ["database_name": "dev", "schema_name": "public", "table_name": "sales", "column_name": name, "ordinal_position": String(position),
         "is_nullable": "YES", "data_type": type, "sort_key": "0", "encoding": "az64"].merging(extra) { _, new in new }
    }
}
