import Foundation

/// The facts a Snowflake table's details carry beyond the shared ones, by the titles the structure tab lists them under.
enum SnowflakeTableProperties {
    /// The table's kind (`SnowflakeTableKind`).
    static let kind = SnowflakeTableKind.property
    /// The clustering key as SHOW TABLES gives it: `LINEAR(REGION, DAY)`.
    static let clusteringKey = "Clustering Key"
    /// How many days Time Travel keeps: "1".
    static let retentionDays = "Data Retention (Days)"
    /// "ON" when the table records its changes for streams.
    static let changeTracking = "Change Tracking"
}

/// Snowflake's DDL text: column definitions, CREATE TABLE, constraints, and the words each kind of object takes.
enum SnowflakeDDL {
    /// A column's definition: `NAME TYPE [COLLATE '…'] [DEFAULT … | AUTOINCREMENT START s INCREMENT i] [NOT NULL]
    /// [COMMENT '…']`.
    static func column(_ draft: RelationalColumnDraft) -> String {
        var text = SnowflakeNames.quoted(draft.name) + " " + typeText(draft.type)
        if let collation = nonEmpty(draft.collation) { text += " COLLATE " + SnowflakeNames.literal(collation) }
        if let identity = draft.identity {
            text += " AUTOINCREMENT START " + number(identity.seed) + " INCREMENT " + number(identity.increment)
        } else if let value = nonEmpty(draft.defaultExpression) {
            text += " DEFAULT " + value
        }
        if !draft.isNullable { text += " NOT NULL" }
        if let comment = nonEmpty(draft.comment) { text += " COMMENT " + SnowflakeNames.literal(comment) }
        return text
    }

    /// A type as written, without the space around it; NUMBER(38,0) for none.
    static func typeText(_ type: String) -> String {
        let trimmed = type.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "NUMBER(38,0)" : trimmed
    }

    /// A seed or step as written, 1 for none.
    private static func number(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? "1" : trimmed
    }

    static func nonEmpty(_ text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    /// CREATE TABLE with its columns and constraints one to a line, then its options and comment:
    /// `CREATE [OR REPLACE] [TRANSIENT] TABLE SHOP.PUBLIC.ORDERS (…) CLUSTER BY (…) [COPY GRANTS] COMMENT = '…'`.
    static func createTable(_ object: RelationalObjectRef, columns: [RelationalColumnDraft], constraints: [RelationalConstraintDraft] = [], comment: String,
                            kind: SnowflakeTableKind = .permanent, orReplace: Bool = false, options: [String] = [], copyGrants: Bool = false) -> String {
        let lines = columns.map(column) + constraints.compactMap(constraint)
        var sql = "CREATE " + (orReplace ? "OR REPLACE " : "") + kind.createWords + "TABLE " + SnowflakeNames.qualified(object) + " (\n  "
            + lines.joined(separator: ",\n  ") + "\n)"
        for option in options { sql += " " + option }
        if copyGrants { sql += " COPY GRANTS" }
        if let comment = nonEmpty(comment) { sql += " COMMENT = " + SnowflakeNames.literal(comment) }
        return sql
    }

    /// A constraint in a table's definition or an ALTER TABLE … ADD: `CONSTRAINT name PRIMARY KEY (…)`, `UNIQUE (…)`,
    /// `FOREIGN KEY (…) REFERENCES … (…)`. Snowflake records them (and enforces NOT NULL, and a hybrid table's keys); it
    /// has no CHECK or exclusion constraints, and NOT NULL and defaults belong to columns: nil for those.
    static func constraint(_ draft: RelationalConstraintDraft) -> String? {
        let columns = "(" + draft.columns.map(SnowflakeNames.quoted).joined(separator: ", ") + ")"
        var body: String
        switch draft.kind {
        case .primaryKey: body = "PRIMARY KEY " + columns
        case .unique: body = "UNIQUE " + columns
        case .foreignKey:
            guard let target = draft.foreignKey else { return nil }
            body = "FOREIGN KEY " + columns + " REFERENCES " + SnowflakeNames.qualified(target.table)
            if !target.columns.isEmpty { body += " (" + target.columns.map(SnowflakeNames.quoted).joined(separator: ", ") + ")" }
            if let action = draft.onUpdate, action != .noAction { body += " ON UPDATE " + action.rawValue }
            if let action = draft.onDelete, action != .noAction { body += " ON DELETE " + action.rawValue }
        case .check, .exclusion, .notNull, .default:
            return nil
        }
        guard !draft.columns.isEmpty else { return nil }
        if let name = nonEmpty(draft.name) { body = "CONSTRAINT " + SnowflakeNames.quoted(name) + " " + body }
        return body
    }

    /// The words an object's kind takes in DDL: TABLE, VIEW, MATERIALIZED VIEW, EXTERNAL TABLE, SEQUENCE.
    static func objectWords(_ kind: RelationalObjectKind) -> String {
        switch kind {
        case .table, .partitionedTable, .foreignTable, .synonym: "TABLE"
        case .view: "VIEW"
        case .materializedView: "MATERIALIZED VIEW"
        case .externalTable: "EXTERNAL TABLE"
        case .sequence: "SEQUENCE"
        }
    }

    /// A function or procedure named with its argument types, as Snowflake tells overloads apart: `SHOP.PUBLIC.TAX(NUMBER,
    /// VARCHAR)`. The routine's `arguments` holds the types, as SHOW FUNCTIONS lists them.
    static func routineName(_ routine: RelationalRoutine) -> String {
        SnowflakeNames.qualified([routine.database, routine.schema, routine.name]) + "(" + argumentTypes(routine.arguments) + ")"
    }

    /// Argument types from a list that may name them too (`A NUMBER, B VARCHAR` → `NUMBER, VARCHAR`); a type's own
    /// arguments (`NUMBER(10,2)`) are kept.
    static func argumentTypes(_ arguments: String) -> String {
        var parts: [String] = []
        var depth = 0
        var current = ""
        for character in arguments {
            if character == "(" { depth += 1 } else if character == ")" { depth -= 1 }
            if character == ",", depth == 0 {
                parts.append(current)
                current = ""
            } else {
                current.append(character)
            }
        }
        parts.append(current)
        return parts.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.map { part in
            let words = part.split(separator: " ", maxSplits: 1).map(String.init)
            // A name before the type: the first word isn't a type Snowflake knows, and a type follows.
            if words.count == 2, SnowflakeColumnTypes.parse(words[0]).base == .other, SnowflakeColumnTypes.parse(words[1]).base != .other {
                return words[1]
            }
            return part
        }.joined(separator: ", ")
    }

    /// The words of a kind of object `.other` targets name ("stage", "file format", "dynamic table"), as DDL writes
    /// them: `STAGE`, `FILE FORMAT`, `DYNAMIC TABLE`.
    static func otherWords(_ kind: String) -> String {
        kind.uppercased().replacingOccurrences(of: "_", with: " ")
    }

    /// A schema-level object's whole name, or an account-level one's own.
    static func otherName(database: String?, schema: String?, name: String) -> String {
        SnowflakeNames.qualified([database ?? "", schema ?? "", name])
    }
}
