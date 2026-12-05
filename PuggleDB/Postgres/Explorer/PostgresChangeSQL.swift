import Foundation
import PuggleDBKit

/// The SQL the explorer, the structure tab and the create dialogs run, written here with every name quoted as
/// PostgreSQL needs it (`orders`, `"Order Lines"`) and every comment as a string literal. Types, defaults, checks and
/// index conditions are SQL the person typed, and go in as typed. Statements come without their semicolons
/// (`PostgresChange` adds them).
nonisolated enum PostgresChangeSQL {
    static func quote(_ name: String) -> String { PostgresSQL.quoteIdentifier(name) }

    /// What ALTER and DROP call a relation: TABLE, VIEW, MATERIALIZED VIEW, FOREIGN TABLE, SEQUENCE.
    static func keyword(_ kind: PGRelationKind) -> String {
        switch kind {
        case .table, .partitionedTable: "TABLE"
        case .view: "VIEW"
        case .materializedView: "MATERIALIZED VIEW"
        case .foreignTable: "FOREIGN TABLE"
        case .sequence: "SEQUENCE"
        }
    }

    private static func comment(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "NULL" : PGValues.literal(trimmed)
    }

    // MARK: Databases and schemas

    /// `CREATE DATABASE shop OWNER pug ENCODING 'UTF8' TEMPLATE template0`, leaving out what isn't chosen.
    static func createDatabase(_ name: String, owner: String, encoding: String, template: String) -> String {
        var statement = "CREATE DATABASE " + quote(name)
        if !owner.isEmpty { statement += " OWNER " + quote(owner) }
        if !encoding.isEmpty { statement += " ENCODING " + PGValues.literal(encoding) }
        if !template.isEmpty { statement += " TEMPLATE " + quote(template) }
        return statement
    }

    /// `DROP DATABASE shop`, `WITH (FORCE)` to disconnect whoever's using it first (PostgreSQL 13 and later).
    static func dropDatabase(_ name: String, force: Bool) -> String {
        "DROP DATABASE " + quote(name) + (force ? " WITH (FORCE)" : "")
    }

    static func commentOnDatabase(_ name: String, _ text: String) -> String {
        "COMMENT ON DATABASE " + quote(name) + " IS " + comment(text)
    }

    static func createSchema(_ name: String, owner: String) -> String {
        "CREATE SCHEMA " + quote(name) + (owner.isEmpty ? "" : " AUTHORIZATION " + quote(owner))
    }

    static func commentOnSchema(_ name: String, _ text: String) -> String {
        "COMMENT ON SCHEMA " + quote(name) + " IS " + comment(text)
    }

    static func dropSchema(_ name: String, cascade: Bool) -> String {
        "DROP SCHEMA " + quote(name) + (cascade ? " CASCADE" : "")
    }

    // MARK: Tables, views and sequences

    static func rename(_ relation: PGRelationRef, kind: PGRelationKind, to name: String) -> String {
        "ALTER \(keyword(kind)) \(relation.qualifiedName) RENAME TO \(quote(name))"
    }

    static func drop(_ relation: PGRelationRef, kind: PGRelationKind, cascade: Bool) -> String {
        "DROP \(keyword(kind)) \(relation.qualifiedName)" + (cascade ? " CASCADE" : "")
    }

    /// DROP for several relations: one statement for each kind's keyword, `DROP VIEW IF EXISTS a, b`, as relations
    /// named in one statement may depend on one another. Views go first, as they're built on tables, and sequences
    /// last, as a table takes the sequences it owns with it: IF EXISTS lets one that's gone already pass.
    static func drop(_ relations: [(ref: PGRelationRef, kind: PGRelationKind)], cascade: Bool) -> [String] {
        ["VIEW", "MATERIALIZED VIEW", "FOREIGN TABLE", "TABLE", "SEQUENCE"].compactMap { word in
            let names = relations.filter { keyword($0.kind) == word }.map(\.ref.qualifiedName)
            return names.isEmpty ? nil : "DROP \(word) IF EXISTS " + names.joined(separator: ", ") + (cascade ? " CASCADE" : "")
        }
    }

    static func commentOnRelation(_ relation: PGRelationRef, kind: PGRelationKind, _ text: String) -> String {
        "COMMENT ON \(keyword(kind)) \(relation.qualifiedName) IS \(comment(text))"
    }

    /// `DROP FUNCTION public.loyalty_tier(points integer)`: a procedure's and an aggregate's say so.
    static func drop(_ function: PGFunction, cascade: Bool) -> String {
        let word = switch function.kind {
        case .procedure: "PROCEDURE"
        case .aggregate: "AGGREGATE"
        case .function, .window: "FUNCTION"
        }
        let arguments = function.kind == .aggregate && function.arguments.isEmpty ? "*" : function.arguments
        return "DROP \(word) \(quote(function.schema)).\(quote(function.name))(\(arguments))" + (cascade ? " CASCADE" : "")
    }

    // MARK: Columns

    /// A column as a CREATE TABLE or ADD COLUMN writes it.
    struct Column: Hashable, Sendable {
        enum Identity: String, Hashable, Sendable, CaseIterable {
            case none, always, byDefault

            var title: String {
                switch self {
                case .none: "None"
                case .always: "Always"
                case .byDefault: "By Default"
                }
            }

            var sql: String? {
                switch self {
                case .none: nil
                case .always: "GENERATED ALWAYS AS IDENTITY"
                case .byDefault: "GENERATED BY DEFAULT AS IDENTITY"
                }
            }
        }

        var name: String
        var type: String
        var isNotNull = false
        /// An SQL expression, or empty for none.
        var defaultExpression = ""
        var identity: Identity = .none
        var isPrimaryKey = false
        var comment = ""

        init(name: String, type: String, isNotNull: Bool = false, defaultExpression: String = "", identity: Identity = .none,
             isPrimaryKey: Bool = false, comment: String = "") {
            self.name = name
            self.type = type
            self.isNotNull = isNotNull
            self.defaultExpression = defaultExpression
            self.identity = identity
            self.isPrimaryKey = isPrimaryKey
            self.comment = comment
        }

        /// `id bigint GENERATED ALWAYS AS IDENTITY`, `name text NOT NULL`, `born date DEFAULT current_date`. NOT NULL
        /// is left out where a primary key or an identity says it already.
        func clause(inlinePrimaryKey: Bool) -> String {
            var parts = [PostgresChangeSQL.quote(name.trimmingCharacters(in: .whitespaces)), type.trimmingCharacters(in: .whitespaces)]
            if let identity = identity.sql { parts.append(identity) }
            if isNotNull, !isPrimaryKey, identity == .none { parts.append("NOT NULL") }
            let expression = defaultExpression.trimmingCharacters(in: .whitespacesAndNewlines)
            if !expression.isEmpty, identity == .none { parts.append("DEFAULT " + expression) }
            if inlinePrimaryKey, isPrimaryKey { parts.append("PRIMARY KEY") }
            return parts.joined(separator: " ")
        }

        /// Why it can't be written as it is, or nil.
        var problem: String? {
            let name = name.trimmingCharacters(in: .whitespaces)
            if name.isEmpty { return "Every column needs a name." }
            if type.trimmingCharacters(in: .whitespaces).isEmpty { return "Give “\(name)” a type." }
            if identity != .none {
                let type = type.trimmingCharacters(in: .whitespaces).lowercased()
                guard ["smallint", "integer", "bigint", "int", "int2", "int4", "int8"].contains(type) else {
                    return "An identity column is a smallint, an integer or a bigint: “\(name)” is \(self.type)."
                }
                if !defaultExpression.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return "“\(name)” can’t have a default and be an identity: its values come from the identity."
                }
            }
            return nil
        }
    }

    /// `ALTER TABLE public.orders ADD COLUMN gift_wrap boolean NOT NULL DEFAULT false`, and its comment.
    static func addColumn(_ column: Column, to relation: PGRelationRef) -> [String] {
        var statements = ["ALTER TABLE \(relation.qualifiedName) ADD COLUMN \(column.clause(inlinePrimaryKey: false))"]
        if !column.comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            statements.append(commentOnColumn(column.name.trimmingCharacters(in: .whitespaces), of: relation, column.comment))
        }
        return statements
    }

    static func commentOnColumn(_ name: String, of relation: PGRelationRef, _ text: String) -> String {
        "COMMENT ON COLUMN \(relation.qualifiedName).\(quote(name)) IS \(comment(text))"
    }

    /// What Edit Column can change.
    struct ColumnEdit: Hashable, Sendable {
        var name: String
        var type: String
        var isNullable: Bool
        /// An SQL expression, or empty for none.
        var defaultExpression: String
        var comment: String

        init(_ column: PGColumnInfo) {
            name = column.name
            type = column.type.name
            isNullable = column.isNullable
            defaultExpression = column.defaultExpression ?? ""
            comment = column.comment ?? ""
        }
    }

    /// The statements that turn `column` into `edit`: one ALTER TABLE for its type (converting each value with
    /// `USING`), nullability and default, then its comment, then its new name. Nothing when nothing changed: a name and a
    /// comment that are what they were stay so, white space and all. Names are compared scalar by scalar, as PostgreSQL
    /// compares them: a new name that differs only in how an accent is written is another name, and is written.
    static func alterColumn(_ column: PGColumnInfo, to edit: ColumnEdit, on relation: PGRelationRef) -> [String] {
        let name = quote(column.name)
        let type = edit.type.trimmingCharacters(in: .whitespaces)
        var actions: [String] = []
        if !type.isEmpty, type != column.type.name {
            actions.append("ALTER COLUMN \(name) TYPE \(type) USING \(name)::\(type)")
        }
        if edit.isNullable != column.isNullable {
            actions.append("ALTER COLUMN \(name) \(edit.isNullable ? "DROP" : "SET") NOT NULL")
        }
        let expression = edit.defaultExpression.trimmingCharacters(in: .whitespacesAndNewlines)
        if expression != (column.defaultExpression ?? "") {
            actions.append(expression.isEmpty ? "ALTER COLUMN \(name) DROP DEFAULT" : "ALTER COLUMN \(name) SET DEFAULT \(expression)")
        }
        var statements: [String] = []
        if !actions.isEmpty {
            statements.append("ALTER TABLE \(relation.qualifiedName)\n    " + actions.joined(separator: ",\n    "))
        }
        let comment = edit.comment.trimmingCharacters(in: .whitespacesAndNewlines)
        if edit.comment != (column.comment ?? ""), comment != (column.comment ?? "") {
            statements.append(commentOnColumn(column.name, of: relation, comment))
        }
        let newName = edit.name.trimmingCharacters(in: .whitespaces)
        if !ScalarName.same(edit.name, column.name), !newName.isEmpty, !ScalarName.same(newName, column.name) {
            statements.append("ALTER TABLE \(relation.qualifiedName) RENAME COLUMN \(name) TO \(quote(newName))")
        }
        return statements
    }

    static func dropColumn(_ name: String, from relation: PGRelationRef, cascade: Bool) -> String {
        "ALTER TABLE \(relation.qualifiedName) DROP COLUMN \(quote(name))" + (cascade ? " CASCADE" : "")
    }

    // MARK: New tables

    /// `CREATE TABLE` with its columns (one primary key column says so in its line, several get a PRIMARY KEY
    /// line), then the table's and the columns' comments.
    static func createTable(_ relation: PGRelationRef, columns: [Column], comment tableComment: String) -> [String] {
        let keys = columns.filter(\.isPrimaryKey)
        var lines = columns.map { $0.clause(inlinePrimaryKey: keys.count == 1) }
        if keys.count > 1 {
            lines.append("PRIMARY KEY (" + keys.map { quote($0.name.trimmingCharacters(in: .whitespaces)) }.joined(separator: ", ") + ")")
        }
        var statements = ["CREATE TABLE \(relation.qualifiedName) (\n" + lines.map { "    " + $0 }.joined(separator: ",\n") + "\n)"]
        if !tableComment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            statements.append(commentOnRelation(relation, kind: .table, tableComment))
        }
        for column in columns where !column.comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            statements.append(commentOnColumn(column.name.trimmingCharacters(in: .whitespaces), of: relation, column.comment))
        }
        return statements
    }

    // MARK: Indexes

    /// One key of an index: a column (quoted) or an expression (in parentheses), descending or not.
    struct IndexKey: Hashable, Sendable {
        var text: String
        var isDescending = false

        init(text: String, isDescending: Bool = false) {
            self.text = text
            self.isDescending = isDescending
        }

        func sql(columns: Set<String>) -> String {
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            let key = columns.contains(trimmed) ? PostgresChangeSQL.quote(trimmed) : "(" + trimmed + ")"
            return key + (isDescending ? " DESC" : "")
        }
    }

    /// `CREATE UNIQUE INDEX CONCURRENTLY orders_status_idx ON public.orders USING gin (status) WHERE …`. Without a
    /// name the server makes one up; btree, the usual method, isn't named.
    static func createIndex(name: String, on relation: PGRelationRef, keys: [IndexKey], columns: Set<String>, method: String,
                            isUnique: Bool, predicate: String, concurrently: Bool) -> String {
        var statement = "CREATE " + (isUnique ? "UNIQUE " : "") + "INDEX " + (concurrently ? "CONCURRENTLY " : "")
        let name = name.trimmingCharacters(in: .whitespaces)
        if !name.isEmpty { statement += quote(name) + " " }
        statement += "ON " + relation.qualifiedName
        if !method.isEmpty, method != "btree" { statement += " USING " + method }
        statement += " (" + keys.map { $0.sql(columns: columns) }.joined(separator: ", ") + ")"
        let predicate = predicate.trimmingCharacters(in: .whitespacesAndNewlines)
        if !predicate.isEmpty { statement += "\nWHERE " + predicate }
        return statement
    }

    /// `DROP INDEX CONCURRENTLY public.orders_open_idx` (an index lives in its table's schema).
    static func dropIndex(_ name: String, on relation: PGRelationRef, concurrently: Bool, cascade: Bool) -> String {
        "DROP INDEX " + (concurrently ? "CONCURRENTLY " : "") + quote(relation.schema) + "." + quote(name) + (cascade ? " CASCADE" : "")
    }

    // MARK: Constraints

    private static func constraintStart(_ name: String, on relation: PGRelationRef) -> String {
        let name = name.trimmingCharacters(in: .whitespaces)
        return "ALTER TABLE \(relation.qualifiedName) ADD " + (name.isEmpty ? "" : "CONSTRAINT \(quote(name)) ")
    }

    static func addForeignKey(name: String, on relation: PGRelationRef, columns: [String], references target: PGRelationRef,
                              referencedColumns: [String], onDelete: PGConstraint.Action, onUpdate: PGConstraint.Action) -> String {
        var statement = constraintStart(name, on: relation) + "FOREIGN KEY (" + columns.map(quote).joined(separator: ", ") + ")\n    REFERENCES "
        statement += target.qualifiedName + " (" + referencedColumns.map(quote).joined(separator: ", ") + ")"
        if onDelete != .noAction { statement += " ON DELETE " + onDelete.rawValue }
        if onUpdate != .noAction { statement += " ON UPDATE " + onUpdate.rawValue }
        return statement
    }

    static func addCheck(name: String, on relation: PGRelationRef, expression: String) -> String {
        constraintStart(name, on: relation) + "CHECK (" + expression.trimmingCharacters(in: .whitespacesAndNewlines) + ")"
    }

    static func addUnique(name: String, on relation: PGRelationRef, columns: [String]) -> String {
        constraintStart(name, on: relation) + "UNIQUE (" + columns.map(quote).joined(separator: ", ") + ")"
    }

    static func dropConstraint(_ name: String, on relation: PGRelationRef, cascade: Bool) -> String {
        "ALTER TABLE \(relation.qualifiedName) DROP CONSTRAINT \(quote(name))" + (cascade ? " CASCADE" : "")
    }

    static func dropTrigger(_ name: String, on relation: PGRelationRef, cascade: Bool) -> String {
        "DROP TRIGGER \(quote(name)) ON \(relation.qualifiedName)" + (cascade ? " CASCADE" : "")
    }

    // MARK: Checking names

    /// Why `name` can't name something new, or nil: it must be there, and PostgreSQL keeps 63 bytes of it.
    static func problem(withName name: String, what: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return "Name the \(what)." }
        if trimmed.utf8.count > 63 { return "PostgreSQL keeps only the first 63 bytes of a name: make it shorter." }
        return nil
    }
}
