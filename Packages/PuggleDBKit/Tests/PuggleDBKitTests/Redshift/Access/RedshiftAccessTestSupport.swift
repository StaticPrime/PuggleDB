import Foundation
@testable import PuggleDBKit

/// Canned Redshift answers for the access tools' tests: a scripted session that answers SQL exactly as sent, and
/// refuses anything else as Redshift refuses a statement it doesn't know.
enum RedshiftAccessCanned {
    /// A session whose runs are answered from `replies`, by SQL exactly as sent; anything else is refused.
    static func session(_ replies: [String: [RelationalEvent]], defaultDatabase: String = "dev") -> ScriptedRelationalSession {
        ScriptedRelationalSession(kind: .redshift, dialect: RedshiftDialect(), serverDescription: "Amazon Redshift 1.0.77467", serverVersion: "1.0.77467",
                                  user: "admin", defaultDatabase: defaultDatabase,
                                  databases: [RelationalDatabase(name: "dev"), RelationalDatabase(name: "shop")]) { sql, _, _ in
            replies[sql] ?? [.message(refusal("syntax error at or near \"\(sql.prefix(12))\""))]
        }
    }

    /// A result set from rows given by column name; a column a row doesn't name is NULL.
    static func rows(_ columns: [String], _ rows: [[String: String]]) -> [RelationalEvent] {
        Scripted.resultSet(columns, rows.map { row in columns.map { row[$0] } })
    }

    /// An error as Redshift sends one.
    static func refusal(_ text: String, code: String = "42601") -> RelationalMessage {
        RelationalMessage(severity: .error, code: code, message: text)
    }

    /// A statement that ran and returned no rows.
    static let done: [RelationalEvent] = [.rowsAffected(0, summary: "")]

    // MARK: Column lists, as AWS's examples print them

    static let showObjectColumns = ["schema_name", "object_name", "object_type", "privilege_type", "identity_id", "identity_name", "identity_type",
                                    "admin_option", "privilege_scope", "database_name", "grantor_name"]
    static let showDatabaseColumns = ["database_name", "privilege_type", "identity_id", "identity_name", "identity_type", "admin_option",
                                      "privilege_scope", "grantor_name"]
    static let showColumnColumns = ["database_name", "schema_name", "table_name", "column_name", "object_type", "privilege_type", "identity_id",
                                    "identity_name", "identity_type", "admin_option", "privilege_scope", "grantor_name"]
    static let showForColumns = ["database_name", "schema_name", "object_name", "object_type", "privilege_type", "identity_id", "identity_name",
                                 "identity_type", "privilege_scope", "grantor_name"]
    static let viewColumns = ["privilege_type", "identity_id", "identity_name", "identity_type", "admin_option"]

    /// A row of SHOW GRANTS ON TABLE or ON SCHEMA.
    static func objectRow(_ privilege: String, _ name: String, _ type: String = "user", option: Bool = false, scope: String = "TABLE",
                          objectType: String = "TABLE", object: String = "orders") -> [String: String] {
        ["schema_name": "public", "object_name": object, "object_type": objectType, "privilege_type": privilege, "identity_id": "100",
         "identity_name": name, "identity_type": type, "admin_option": option ? "t" : "f", "privilege_scope": scope, "database_name": "shop",
         "grantor_name": "dbadmin"]
    }
}
