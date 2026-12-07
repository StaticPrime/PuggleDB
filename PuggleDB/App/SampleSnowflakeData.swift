#if DEBUG
import Foundation
import PuggleDBKit

/// What the made-up Snowflake account holds, and its answers: SHOW and DESCRIBE with Snowflake's own columns (lower
/// case, as Snowflake names them), USE, transactions, table pages and counts, and row changes. A statement that needs a
/// warehouse in a session without one gets error 000606; one it doesn't know, a syntax error.
nonisolated enum SampleSnowflakeData {
    static let version = "9.38.1"

    struct Column {
        let name: String
        let type: String
        let category: RelationalValueCategory
        var nullable = true
        var primaryKey = false
        var defaultValue: String?
        var comment: String?
    }

    struct Table {
        let name: String
        let columns: [Column]
        let rows: [RelationalRow]
        var comment = ""
        /// A view's text; nil for a table.
        var viewText: String?

        var isView: Bool { viewText != nil }
    }

    static let tables: [Table] = [
        Table(name: "CUSTOMERS", columns: [
            Column(name: "ID", type: "NUMBER(38,0)", category: .integer, nullable: false, primaryKey: true),
            Column(name: "NAME", type: "VARCHAR(100)", category: .text, nullable: false),
            Column(name: "EMAIL", type: "VARCHAR(200)", category: .text),
            Column(name: "CREATED_AT", type: "TIMESTAMP_NTZ(9)", category: .timestamp, defaultValue: "CURRENT_TIMESTAMP()"),
        ], rows: [
            ["1", "Biscuit", "biscuit@pugshop.example", "2026-01-04 09:15:00.000"],
            ["2", "Waffles", "waffles@pugshop.example", "2026-02-11 14:02:00.000"],
            ["3", "Noodle", nil, "2026-03-22 18:40:00.000"],
        ], comment: "Who buys from the shop"),
        Table(name: "ORDERS", columns: [
            Column(name: "ID", type: "NUMBER(38,0)", category: .integer, nullable: false, primaryKey: true),
            Column(name: "CUSTOMER_ID", type: "NUMBER(38,0)", category: .integer, nullable: false),
            Column(name: "TOTAL", type: "NUMBER(10,2)", category: .decimal),
            Column(name: "STATUS", type: "VARCHAR(20)", category: .text, defaultValue: "'open'"),
        ], rows: [
            ["101", "1", "24.50", "open"],
            ["102", "2", "8.00", "shipped"],
            ["103", "1", "61.25", "open"],
        ]),
        Table(name: "EVENTS", columns: [
            Column(name: "AT", type: "TIMESTAMP_NTZ(9)", category: .timestamp),
            Column(name: "KIND", type: "VARCHAR(40)", category: .text),
            Column(name: "PAYLOAD", type: "VARIANT", category: .json),
        ], rows: [
            ["2026-03-01 10:00:00.000", "visit", "{\"page\": \"/treats\"}"],
            ["2026-03-01 10:02:30.000", "cart", "{\"item\": 7}"],
        ], comment: "Clicks, kept without a key"),
        Table(name: "OPEN_ORDERS", columns: [
            Column(name: "ID", type: "NUMBER(38,0)", category: .integer),
            Column(name: "CUSTOMER_ID", type: "NUMBER(38,0)", category: .integer),
            Column(name: "TOTAL", type: "NUMBER(10,2)", category: .decimal),
        ], rows: [
            ["101", "1", "24.50"],
            ["103", "1", "61.25"],
        ], viewText: "create view OPEN_ORDERS as select ID, CUSTOMER_ID, TOTAL from ORDERS where STATUS = 'open'"),
    ]

    static let warehouses: [(name: String, state: String, size: String)] = [("COMPUTE_WH", "SUSPENDED", "X-Small"), ("REPORTING_WH", "STARTED", "Small")]
    static let roles = ["ACCOUNTADMIN", "PUBLIC", "SYSADMIN"]
    static let schemas = ["SHOP": ["INFORMATION_SCHEMA", "PUBLIC"], "SNOWFLAKE": ["ACCOUNT_USAGE", "INFORMATION_SCHEMA"]]

    static let databases = [
        RelationalDatabase(name: "SHOP", owner: "SYSADMIN", state: "STANDARD"),
        RelationalDatabase(name: "SNOWFLAKE", isSystem: true, state: "APPLICATION"),
    ]

    /// Where a new session starts: the profile's role, warehouse, database and schema, else the user's defaults
    /// (SYSADMIN, no warehouse, SHOP.PUBLIC).
    static func startingContext(_ profile: SnowflakeProfile) -> SnowflakeSessionContext {
        func or(_ text: String, _ fallback: String) -> String { text.isEmpty ? fallback : text.uppercased() }
        return SnowflakeSessionContext(database: or(profile.database, "SHOP"), schema: or(profile.schema, "PUBLIC"), warehouse: profile.warehouse.uppercased(),
                                       role: or(profile.role, "SYSADMIN"))
    }

    static func queryID(_ number: Int) -> String {
        "01b9a0c2-0000-4a1e-0000-" + String(format: "%012d", number)
    }

    // MARK: USE

    /// The USE statement a change sends.
    static func useStatement(_ change: SnowflakeContextChange) -> String {
        let dialect = SnowflakeDialect()
        return switch change {
        case .database(let name): "USE DATABASE " + dialect.quoteIdentifier(name)
        case .schema(let name, let database?): "USE SCHEMA " + dialect.quoteIdentifier(database) + "." + dialect.quoteIdentifier(name)
        case .schema(let name, nil): "USE SCHEMA " + dialect.quoteIdentifier(name)
        case .warehouse(let name): "USE WAREHOUSE " + dialect.quoteIdentifier(name)
        case .role(let name): "USE ROLE " + dialect.quoteIdentifier(name)
        }
    }

    /// The USE statements that move a session from one context to another.
    static func useStatements(from old: SnowflakeSessionContext, to new: SnowflakeSessionContext) -> [String] {
        var changes: [SnowflakeContextChange] = []
        if new.role != old.role, !new.role.isEmpty { changes.append(.role(new.role)) }
        if new.warehouse != old.warehouse, !new.warehouse.isEmpty { changes.append(.warehouse(new.warehouse)) }
        if new.database != old.database, !new.database.isEmpty { changes.append(.database(new.database)) }
        if (new.schema != old.schema || new.database != old.database), !new.schema.isEmpty {
            changes.append(.schema(new.schema, database: new.database.isEmpty ? nil : new.database))
        }
        return changes.map(useStatement)
    }

    /// Follows a USE statement; Snowflake's error when what it names doesn't exist.
    static func use(_ statement: String, context: inout SnowflakeSessionContext) -> SnowflakeError? {
        let words = statement.split(separator: " ", maxSplits: 2).map(String.init)
        guard words.count >= 2 else { return syntaxError(statement) }
        let kind = words.count == 3 ? words[1].uppercased() : "DATABASE"
        let parts = (words.count == 3 ? words[2] : words[1]).split(separator: ".").map { name(String($0)) }
        let missing = SnowflakeError(.other, code: 2043, sqlState: "02000", message: "SQL compilation error:\nObject does not exist, or operation cannot be performed.")
        switch kind {
        case "WAREHOUSE":
            guard let name = parts.last, warehouses.contains(where: { $0.name == name }) else { return missing }
            context.warehouse = name
        case "ROLE":
            guard let name = parts.last, roles.contains(name) else { return missing }
            context.role = name
        case "DATABASE":
            guard let name = parts.last, let inside = schemas[name] else { return missing }
            context.database = name
            context.schema = inside.contains("PUBLIC") ? "PUBLIC" : ""
        case "SCHEMA":
            let database = parts.count > 1 ? parts[0] : context.database
            guard let name = parts.last, schemas[database]?.contains(name) == true else { return missing }
            context.database = database
            context.schema = name
        default:
            return syntaxError(statement)
        }
        return nil
    }

    /// A name as Snowflake keeps it: unquoted ones in upper case.
    static func name(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("\""), trimmed.hasSuffix("\""), trimmed.count >= 2 {
            return String(trimmed.dropFirst().dropLast()).replacingOccurrences(of: "\"\"", with: "\"")
        }
        return trimmed.uppercased()
    }

    // MARK: Answers

    /// The events Snowflake sends for a statement, following what it changes in the session.
    static func answer(to sql: String, parameters: [RelationalParameter] = [], context: inout SnowflakeSessionContext) -> [RelationalEvent] {
        var text = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix(";") { text = String(text.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines) }
        let upper = text.uppercased()
        if let answer = toolsAnswer(to: text, upper: upper) { return answer }
        if let answer = filesAnswer(to: text, upper: upper) { return answer }
        let done = RelationalEvent.rowsAffected(0, summary: "Statement executed successfully.")
        if let answer = opsAnswer(text, upper: upper, context: context) { return answer }
        if upper.hasPrefix("USE ") {
            let database = context.database
            if let problem = use(text, context: &context) { return [.message(problem.serverMessage)] }
            return context.database == database ? [done] : [.databaseChanged(context.database), done]
        }
        if let staged = stageAnswer(to: text, upper: upper, context: context) { return staged }
        if let answer = accessAnswer(to: text, upper: upper, context: context) { return answer }
        if upper.hasPrefix("SHOW ") || upper.hasPrefix("DESCRIBE ") || upper.hasPrefix("DESC ") { return show(upper, context: context) }
        if ["BEGIN", "BEGIN TRANSACTION", "START TRANSACTION", "BEGIN WORK"].contains(upper) { return [.transactionStatus(.inTransaction), done] }
        if ["COMMIT", "ROLLBACK", "COMMIT WORK", "ROLLBACK WORK"].contains(upper) { return [.transactionStatus(.idle), done] }
        let first = upper.split(whereSeparator: { $0.isWhitespace || $0 == "(" }).first.map(String.init) ?? ""
        let reads = (first == "SELECT" || first == "WITH") && upper.contains(" FROM ")
        if reads || ["INSERT", "UPDATE", "DELETE", "MERGE"].contains(first), context.warehouse.isEmpty {
            return [.message(SnowflakeError(.noWarehouse, code: 606, sqlState: "57P03",
                                            message: "No active warehouse selected in the current session.  Select an active warehouse with the 'use warehouse' command.")
                .serverMessage)]
        }
        switch first {
        case "SELECT" where reads:
            return select(text, upper: upper, parameters: parameters)
        case "SELECT":
            return value(text, context: context)
        case "UPDATE": return [.rowsAffected(1, summary: "1 row updated.")]
        case "INSERT": return [.rowsAffected(1, summary: "1 row inserted.")]
        case "DELETE": return [.rowsAffected(1, summary: "1 row deleted.")]
        case "CREATE", "ALTER", "DROP", "COMMENT", "GRANT", "REVOKE", "TRUNCATE", "UNDROP", "CALL":
            return [done]
        default:
            return [.message(syntaxError(text).serverMessage)]
        }
    }

    private static func syntaxError(_ text: String) -> SnowflakeError {
        let word = text.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? text
        return SnowflakeError(.other, code: 1003, sqlState: "42000", message: "SQL compilation error:\nsyntax error line 1 at position 0 unexpected '\(word)'.",
                              line: 1, position: 0)
    }

    /// A result set of text columns, with rows of values by column (missing ones NULL).
    static func show(_ columns: [String], _ rows: [[String: String]]) -> [RelationalEvent] {
        let type = RelationalColumnType(name: "VARCHAR", category: .text)
        let values: [RelationalRow] = rows.map { row in columns.map { row[$0] } }
        return [.columns(columns.map { RelationalColumn(name: $0, type: type) }), .rows(RelationalRowBatch(rows: values)),
                .resultEnded(rowCount: values.count, summary: values.count == 1 ? "1 row" : "\(values.count) rows")]
    }

    private static func table(named text: String) -> Table? {
        let last = text.split(separator: ".").last.map { name(String($0)) } ?? ""
        return tables.first { $0.name == last }
    }

    /// The name after `marker` in a statement, up to the next space.
    private static func word(after marker: String, in upper: String) -> String? {
        guard let range = upper.range(of: marker) else { return nil }
        return upper[range.upperBound...].split(whereSeparator: \.isWhitespace).first.map(String.init)
    }

    // MARK: SHOW and DESCRIBE

    static let tableColumns = ["created_on", "name", "database_name", "schema_name", "kind", "comment", "cluster_by", "rows", "bytes", "owner",
                               "retention_time", "change_tracking", "is_external", "is_event", "is_hybrid", "is_iceberg"]
    static let objectColumns = ["created_on", "name", "database_name", "schema_name", "kind", "comment", "rows", "bytes", "owner", "is_hybrid", "is_dynamic",
                                "is_iceberg"]
    static let viewColumns = ["created_on", "name", "database_name", "schema_name", "owner", "comment", "text", "is_secure", "is_materialized"]
    static let describeColumns = ["name", "type", "kind", "null?", "default", "primary key", "unique key", "check", "expression", "comment"]
    static let keyColumns = ["created_on", "database_name", "schema_name", "table_name", "column_name", "key_sequence", "constraint_name", "comment"]
    static let foreignKeyColumns = ["pk_database_name", "pk_schema_name", "pk_table_name", "pk_column_name", "fk_database_name", "fk_schema_name",
                                    "fk_table_name", "fk_column_name", "key_sequence", "update_rule", "delete_rule", "fk_name", "pk_name"]

    private static func show(_ upper: String, context: SnowflakeSessionContext) -> [RelationalEvent] {
        let inPublic = upper.contains("IN SCHEMA SHOP.PUBLIC")
        let like = word(after: " LIKE '", in: upper).map { String($0.prefix { $0 != "'" }).replacingOccurrences(of: "\\", with: "") }
        func listed(_ kinds: (Table) -> Bool) -> [Table] {
            guard inPublic else { return [] }
            return tables.filter { kinds($0) && (like == nil || like == "%" || $0.name == like) }
        }
        func row(_ table: Table, kind: String) -> [String: String] {
            ["created_on": "2026-01-02 08:00:00.000 -0800", "name": table.name, "database_name": "SHOP", "schema_name": "PUBLIC", "kind": kind,
             "comment": table.comment, "cluster_by": "", "rows": String(table.rows.count), "bytes": String(1024 * table.rows.count), "owner": "SYSADMIN",
             "retention_time": "1", "change_tracking": "OFF", "is_external": "N", "is_event": "N", "is_hybrid": "N", "is_iceberg": "N", "is_dynamic": "N"]
        }
        if upper.hasPrefix("SHOW DATABASES") {
            return show(["created_on", "name", "is_default", "is_current", "origin", "owner", "comment", "options", "retention_time", "kind"], [
                ["name": "SHOP", "kind": "STANDARD", "owner": "SYSADMIN", "is_current": context.database == "SHOP" ? "Y" : "N", "retention_time": "1"],
                ["name": "SNOWFLAKE", "kind": "APPLICATION", "origin": "SNOWFLAKE", "is_current": context.database == "SNOWFLAKE" ? "Y" : "N"],
            ])
        }
        if upper.hasPrefix("SHOW SCHEMAS") {
            let database = word(after: "IN DATABASE ", in: upper).map(name) ?? context.database
            return show(["created_on", "name", "is_default", "is_current", "database_name", "owner", "comment", "options", "retention_time"],
                        (schemas[database] ?? []).map { ["name": $0, "database_name": database, "owner": $0 == "PUBLIC" ? "SYSADMIN" : ""] })
        }
        if upper.hasPrefix("SHOW TABLES") { return show(tableColumns, listed { !$0.isView }.map { row($0, kind: "TABLE") }) }
        if upper.hasPrefix("SHOW OBJECTS") { return show(objectColumns, listed { _ in true }.map { row($0, kind: $0.isView ? "VIEW" : "TABLE") }) }
        if upper.hasPrefix("SHOW VIEWS") {
            return show(viewColumns, listed(\.isView).map { view in
                row(view, kind: "VIEW").merging(["text": view.viewText ?? "", "is_secure": "false", "is_materialized": "false"]) { _, new in new }
            })
        }
        if upper.hasPrefix("SHOW PRIMARY KEYS IN TABLE "), let keyed = word(after: "IN TABLE ", in: upper).flatMap(table(named:)) {
            return show(keyColumns, keyed.columns.filter(\.primaryKey).enumerated().map { index, column in
                ["database_name": "SHOP", "schema_name": "PUBLIC", "table_name": keyed.name, "column_name": column.name, "key_sequence": String(index + 1),
                 "constraint_name": "SYS_CONSTRAINT_" + keyed.name]
            })
        }
        if upper.hasPrefix("SHOW IMPORTED KEYS") || upper.hasPrefix("SHOW EXPORTED KEYS") {
            let named = word(after: "IN TABLE ", in: upper).flatMap(table(named:))?.name
            let imported = upper.hasPrefix("SHOW IMPORTED")
            let applies = imported ? named == "ORDERS" : named == "CUSTOMERS"
            return show(foreignKeyColumns, applies ? [[
                "pk_database_name": "SHOP", "pk_schema_name": "PUBLIC", "pk_table_name": "CUSTOMERS", "pk_column_name": "ID", "fk_database_name": "SHOP",
                "fk_schema_name": "PUBLIC", "fk_table_name": "ORDERS", "fk_column_name": "CUSTOMER_ID", "key_sequence": "1", "update_rule": "NO ACTION",
                "delete_rule": "NO ACTION", "fk_name": "FK_ORDERS_CUSTOMER", "pk_name": "SYS_CONSTRAINT_CUSTOMERS",
            ]] : [])
        }
        if upper.hasPrefix("SHOW UNIQUE KEYS") { return show(keyColumns, []) }
        if upper.hasPrefix("DESCRIBE ") || upper.hasPrefix("DESC ") {
            guard let described = upper.split(whereSeparator: \.isWhitespace).dropFirst(2).first.flatMap({ table(named: String($0)) }) else {
                return [.message(SnowflakeError(.other, code: 2003, sqlState: "02000",
                                                message: "SQL compilation error:\nTable does not exist or not authorized.").serverMessage)]
            }
            return show(describeColumns, described.columns.map { column in
                var fields = ["name": column.name, "type": column.type, "kind": "COLUMN", "null?": column.nullable ? "Y" : "N",
                              "primary key": column.primaryKey ? "Y" : "N", "unique key": "N"]
                fields["default"] = column.defaultValue
                fields["comment"] = column.comment
                return fields
            })
        }
        if upper.hasPrefix("SHOW WAREHOUSES") {
            return show(["name", "state", "type", "size", "is_current", "owner", "auto_suspend", "auto_resume"], warehouses.map { warehouse in
                ["name": warehouse.name, "state": warehouse.state, "type": "STANDARD", "size": warehouse.size,
                 "is_current": warehouse.name == context.warehouse ? "Y" : "N", "owner": "SYSADMIN", "auto_suspend": "60", "auto_resume": "true"]
            })
        }
        if upper.hasPrefix("SHOW ROLES") {
            return show(["created_on", "name", "is_default", "is_current", "comment", "owner"], roles.map { role in
                ["name": role, "is_default": role == "SYSADMIN" ? "Y" : "N", "is_current": role == context.role ? "Y" : "N"]
            })
        }
        if upper.hasPrefix("SHOW USERS") {
            return show(["name", "login_name", "display_name", "disabled", "type", "snowflake_lock"], [
                ["name": "PUGGLE", "login_name": "PUGGLE", "display_name": "Puggle", "disabled": "false", "type": "PERSON"],
                ["name": "LOADER", "login_name": "LOADER", "display_name": "LOADER", "disabled": "false", "type": "SERVICE"],
            ])
        }
        // Stages, file formats, sequences and the rest: none.
        return show(["created_on", "name", "database_name", "schema_name", "owner", "comment"], [])
    }

    // MARK: SELECT

    /// A page of a table's rows (LIMIT … OFFSET), or its count; rows found by `column = ?` (and `IS NULL`) conditions are
    /// those whose values match the parameters, as a submitted change reads its row again.
    private static func select(_ text: String, upper: String, parameters: [RelationalParameter]) -> [RelationalEvent] {
        guard let named = word(after: " FROM ", in: upper), let found = table(named: named.trimmingCharacters(in: CharacterSet(charactersIn: ";)"))) else {
            return [.message(SnowflakeError(.other, code: 2003, sqlState: "42S02",
                                            message: "SQL compilation error:\nObject does not exist or not authorized.").serverMessage)]
        }
        if upper.hasPrefix("SELECT COUNT(*)") {
            return result([RelationalColumn(name: "COUNT(*)", type: RelationalColumnType(name: "NUMBER(18,0)", category: .integer))],
                          [[String(found.rows.count)]])
        }
        var rows = found.rows
        if let start = upper.range(of: " WHERE ") {
            var clause = String(upper[start.upperBound...])
            for stop in [" ORDER BY ", " LIMIT "] {
                if let end = clause.range(of: stop) { clause = String(clause[..<end.lowerBound]) }
            }
            var values = parameters.map(\.value).makeIterator()
            var tests: [(column: Int, value: String?)] = []
            for condition in clause.components(separatedBy: " AND ") {
                let part = condition.trimmingCharacters(in: CharacterSet(charactersIn: " ()"))
                let (columnText, value): (String, String?) = if part.hasSuffix(" = ?") {
                    (String(part.dropLast(4)), values.next() ?? nil)
                } else if part.hasSuffix(" IS NULL") {
                    (String(part.dropLast(8)), nil)
                } else {
                    ("", nil)
                }
                guard let column = found.columns.firstIndex(where: { $0.name == name(columnText) }) else {
                    tests = []
                    break
                }
                tests.append((column, value))
            }
            if !tests.isEmpty { rows = rows.filter { row in tests.allSatisfy { row.indices.contains($0.column) && row[$0.column] == $0.value } } }
        }
        if let range = upper.range(of: #"LIMIT (\d+) OFFSET (\d+)"#, options: .regularExpression) {
            let numbers = upper[range].split(separator: " ").compactMap { Int($0) }
            if numbers.count == 2 { rows = Array(rows.dropFirst(numbers[1]).prefix(numbers[0])) }
        }
        return result(found.columns.map { RelationalColumn(name: $0.name, type: RelationalColumnType(name: $0.type, category: $0.category)) }, rows)
    }

    /// A SELECT without a table: the session's names, Snowflake's version, or what was selected.
    private static func value(_ text: String, context: SnowflakeSessionContext) -> [RelationalEvent] {
        let expression = String(text.dropFirst("SELECT".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        let value: String = switch expression.uppercased() {
        case "CURRENT_WAREHOUSE()": context.warehouse
        case "CURRENT_ROLE()": context.role
        case "CURRENT_DATABASE()": context.database
        case "CURRENT_SCHEMA()": context.schema
        case "CURRENT_VERSION()": version
        default: expression.trimmingCharacters(in: CharacterSet(charactersIn: "'"))
        }
        return result([RelationalColumn(name: expression.uppercased(), type: RelationalColumnType(name: "VARCHAR", category: .text))], [[value]])
    }

    private static func result(_ columns: [RelationalColumn], _ rows: [RelationalRow]) -> [RelationalEvent] {
        [.columns(columns), .rows(RelationalRowBatch(rows: rows)), .resultEnded(rowCount: rows.count, summary: rows.count == 1 ? "1 row" : "\(rows.count) rows")]
    }
}
#endif
