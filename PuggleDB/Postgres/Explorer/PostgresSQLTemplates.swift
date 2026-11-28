import Foundation
import PuggleDBKit

/// The statements Generate SQL opens in a console, for a table's or a view's columns: SELECT, INSERT, UPDATE and
/// DELETE, with `:name` parameters for the values (the console asks for them when the statement runs), and the
/// templates New View and New Console start with.
nonisolated enum PostgresSQLTemplates {
    enum Kind: String, CaseIterable, Sendable {
        case select = "SELECT"
        case insert = "INSERT"
        case update = "UPDATE"
        case delete = "DELETE"
    }

    /// The statement, for a relation with these columns; `key` is the columns that pick out one row (its primary
    /// key), empty when it has none.
    static func template(_ kind: Kind, for relation: PGRelationRef, columns: [PGColumnInfo], key: [String]) -> String {
        let names = parameterNames(columns.map(\.name))
        func parameter(_ column: String) -> String { ":" + (names[column] ?? "value") }
        let table = relation.qualifiedName
        // Columns PostgreSQL fills in itself: generated ones, and identities (an INSERT may set one made BY DEFAULT,
        // but the point of it is not to).
        let writable = columns.filter { $0.generatedExpression == nil && $0.identity == .none }
        switch kind {
        case .select:
            let list = columns.isEmpty ? ["*"] : columns.map { PostgresSQL.quoteIdentifier($0.name) }
            return "SELECT\n" + list.map { "    " + $0 }.joined(separator: ",\n") + "\nFROM \(table)\nLIMIT 100;\n"
        case .insert:
            let list = writable.isEmpty ? columns : writable
            return "INSERT INTO \(table) (\n" + list.map { "    " + PostgresSQL.quoteIdentifier($0.name) }.joined(separator: ",\n")
                + "\n) VALUES (\n" + list.map { "    " + parameter($0.name) }.joined(separator: ",\n") + "\n);\n"
        case .update:
            let set = writable.filter { !key.contains($0.name) }
            let assignments = (set.isEmpty ? writable : set).map { "    \(PostgresSQL.quoteIdentifier($0.name)) = \(parameter($0.name))" }
            return "UPDATE \(table)\nSET\n" + assignments.joined(separator: ",\n") + "\n" + condition(key, parameter: parameter) + ";\n"
        case .delete:
            return "DELETE FROM \(table)\n" + condition(key, parameter: parameter) + ";\n"
        }
    }

    /// `WHERE id = :id`, or, without a key, a condition that matches nothing until it's written.
    private static func condition(_ key: [String], parameter: (String) -> String) -> String {
        guard !key.isEmpty else { return "-- The table has no primary key: say which rows, in place of false.\nWHERE false" }
        return "WHERE " + key.map { "\(PostgresSQL.quoteIdentifier($0)) = \(parameter($0))" }.joined(separator: "\n  AND ")
    }

    /// A parameter name for each column: `:customer_id` for customer_id, `:order_date` for "Order Date", never the
    /// same twice.
    static func parameterNames(_ columns: [String]) -> [String: String] {
        var used: Set<String> = []
        var names: [String: String] = [:]
        for column in columns {
            var name = String(column.lowercased().unicodeScalars.map { scalar -> Character in
                CharacterSet.alphanumerics.contains(scalar) && scalar.isASCII ? Character(scalar) : "_"
            })
            if name.isEmpty || name.first?.isNumber == true { name = "_" + name }
            var unique = name
            var number = 2
            while used.contains(unique) {
                unique = name + "_\(number)"
                number += 1
            }
            used.insert(unique)
            names[column] = unique
        }
        return names
    }

    /// New View's console: a view on `relation` (or on nothing yet) to edit and run.
    static func createView(in schema: String, on relation: PGRelationRef?) -> String {
        let name = PostgresSQL.quoteIdentifier(schema) + ".new_view"
        let query = relation.map { "SELECT *\nFROM \($0.qualifiedName)" } ?? "SELECT 1 AS example"
        return "-- A view is a saved query: name it, write its query, then run this.\nCREATE VIEW \(name) AS\n\(query);\n"
    }

    /// A console on a schema starts by putting it first in the search path, so its tables need no schema.
    static func searchPath(_ schema: String) -> String {
        let path = schema == "public" ? "public" : PostgresSQL.quoteIdentifier(schema) + ", public"
        return "SET search_path TO \(path);\n\n"
    }
}
