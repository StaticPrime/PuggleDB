import Foundation

/// The SQL the structure tab and the create, alter and drop forms run on MySQL. Each string is one statement, sent as
/// it is and in order on one connection (MySQL takes one statement at a time); names are backtick-quoted, objects are
/// named `` `database`.`name` ``, and what a form typed (types, defaults, checks) goes in as typed. What MySQL can’t do
/// becomes a `SIGNAL` that says so, so nothing fails silently.
enum MySQLDDLStatements {
    typealias Text = MySQLCatalogText

    // MARK: Options

    /// What the forms offer: MySQL’s common column types (with UNSIGNED, ENUM, SET, JSON and the spatial types),
    /// BTREE, FULLTEXT and SPATIAL indexes, no cascading drops (MySQL ignores CASCADE), indexes built without blocking
    /// writes (ALGORITHM=INPLACE, LOCK=NONE), and 64-character names.
    static func ddlOptions(server: MySQLServerInfo?) -> RelationalDDLOptions {
        let types = ["int", "int unsigned", "bigint", "bigint unsigned", "tinyint", "smallint", "mediumint", "tinyint(1)", "decimal(10,2)", "float",
                     "double", "bit(1)", "char(36)", "varchar(255)", "tinytext", "text", "mediumtext", "longtext", "binary(16)", "varbinary(255)", "blob",
                     "mediumblob", "longblob", "date", "time", "datetime", "datetime(6)", "timestamp", "timestamp(6)", "year", "json", "enum('a','b')",
                     "set('a','b')", "geometry", "point", "linestring", "polygon", "multipoint", "multilinestring", "multipolygon", "geometrycollection"]
        guard let server, server.isMariaDB else {
            return RelationalDDLOptions(columnTypes: types, indexMethods: ["BTREE", "FULLTEXT", "SPATIAL", "HASH"], dropsCascade: false,
                                        buildsIndexesOnline: true, truncateOptions: [], maxIdentifierLength: 64)
        }
        // MariaDB’s own types: UUID, INET4 and INET6, and from 11.7 VECTOR with its index.
        let vectors = server.mariaDBHasVectors
        return RelationalDDLOptions(columnTypes: types + ["uuid", "inet4", "inet6"] + (vectors ? ["vector(3)"] : []),
                                    indexMethods: ["BTREE", "FULLTEXT", "SPATIAL", "HASH"] + (vectors ? ["VECTOR"] : []), dropsCascade: false,
                                    buildsIndexesOnline: true, truncateOptions: [], maxIdentifierLength: 64)
    }

    /// A statement that fails with the sentence, for what MySQL can’t do: `SIGNAL SQLSTATE '45000'`, which MySQL 8 runs
    /// on its own, outside a stored program. The message is cut to MySQL’s limit of 128 characters.
    static func refusal(_ sentence: String) -> String {
        let message = sentence.count > 128 ? String(sentence.prefix(127)) + "…" : sentence
        return "SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = " + Text.literal(message)
    }

    /// The statements, unless MySQL can’t keep one of the new names in them: then a refusal.
    static func naming(_ names: String..., server: MySQLServerInfo? = nil, statements: () -> [String]) -> [String] {
        naming(names, server: server, statements: statements)
    }

    /// The statements, unless MySQL can’t keep one of the new names or comments in them: then a refusal.
    static func naming(_ names: [String], comments: [String?] = [], server: MySQLServerInfo? = nil, statements: () -> [String]) -> [String] {
        let problem = names.lazy.compactMap { MySQLQuoting.nameProblem($0, server: server) }.first
            ?? comments.lazy.compactMap { $0.flatMap { MySQLQuoting.commentProblem($0, server: server) } }.first
        return problem.map { [refusal($0)] } ?? statements()
    }

    // MARK: Lost characters

    /// Why a column can’t be written as the draft has it, in a sentence: its default or expression holds characters MySQL
    /// didn’t give back (`MySQLCatalogText.lostCharacter`), or it keeps ENUM or SET labels with “?”, which MySQL also writes
    /// for an emoji in a label, in a character set that holds emoji: the labels of `original` when changing it, or the
    /// draft’s own when it copies a column read from the server (`isCopy`: Duplicate Table). Nil when it can be.
    static func lostTextProblem(_ draft: RelationalColumnDraft, original: RelationalColumnInfo? = nil, isCopy: Bool = false,
                                server: MySQLServerInfo? = nil) -> String? {
        let name = mySQLOrMariaDB(server)
        let then = isCopy ? "copy the table with CREATE TABLE … LIKE." : "type it again to change the column."
        if Text.hasLostCharacters(draft.computedExpression) {
            return "\(name) doesn’t give back the emoji in “\(draft.name)”’s expression (shown as \u{FFFD}): " + then
        }
        if Text.hasLostCharacters(draft.defaultExpression) {
            return "\(name) doesn’t give back the emoji in “\(draft.name)”’s default (shown as \u{FFFD}): " + then
        }
        let read: (labels: String, collation: String?)? = original.map { ($0.type.name, $0.collation) } ?? (isCopy ? (draft.type, draft.collation) : nil)
        guard let read, ["enum", "set"].contains(MySQLCatalogTypeNames.baseType(draft.type)) else { return nil }
        let doubtful = doubtfulLabels(of: read.labels, collation: read.collation)
        guard MySQLCatalogTypeNames.labels(in: draft.type).contains(where: { label in doubtful.contains { MySQLQuoting.isSameText($0, label) } }) else { return nil }
        return "\(name) shows emoji in “\(draft.name)”’s labels as “?”: " + (isCopy ? then : "type them again, or change the column in a console.")
    }

    /// An ENUM or SET type’s labels with “?”, which MySQL also writes for an emoji in a label, when its character set (from
    /// `collation`, utf8mb4 without one) holds emoji; none for another type or character set.
    static func doubtfulLabels(of type: String, collation: String?) -> [String] {
        guard ["enum", "set"].contains(MySQLCatalogTypeNames.baseType(type)),
              ["utf8mb4", "utf16", "utf16le", "utf32", "gb18030"].contains(MySQLCatalogTypeNames.characterSet(ofCollation: collation ?? "utf8mb4"))
        else { return [] }
        return MySQLCatalogTypeNames.labels(in: type).filter { $0.unicodeScalars.contains("?") }
    }

    // MARK: Columns

    /// A column as CREATE TABLE, ADD COLUMN and MODIFY write it:
    /// `` `name` type [COLLATE c] [NOT NULL|NULL] [DEFAULT …] [ON UPDATE …] [INVISIBLE] [AUTO_INCREMENT] [COMMENT '…'] ``,
    /// or `` `name` type [COLLATE c] GENERATED ALWAYS AS (expression) VIRTUAL|STORED [NOT NULL|NULL] [INVISIBLE]
    /// [COMMENT '…'] ``. The type may carry `SRID n`; the default may end with `ON UPDATE …` (or be only that). The name is
    /// written as it is (forms trim what’s typed): one that begins with a space is another column’s without it.
    static func columnDefinition(_ column: RelationalColumnDraft, isInvisible: Bool = false, server: MySQLServerInfo?) -> String {
        let noBackslashEscapes = Text.noBackslashEscapes(server)
        let isMariaDB = isMariaDBServer(server)
        var parts = [Text.quote(column.name), isMariaDB ? MariaDBDDL.typeName(column.type) : column.type.trimmingCharacters(in: .whitespaces)]
        if let collation = column.collation?.trimmingCharacters(in: .whitespaces), !collation.isEmpty { parts.append("COLLATE " + collation) }
        if isMariaDB, let period = MariaDBDDL.systemTime(column.computedExpression) {
            // A system-versioned table’s period column: the server writes it.
            parts.append("GENERATED ALWAYS AS " + period.rawValue)
        } else if let expression = column.computedExpression?.trimmingCharacters(in: .whitespacesAndNewlines), !expression.isEmpty {
            parts.append("GENERATED ALWAYS AS " + Text.parenthesized(expression) + (column.isPersisted ? " STORED" : " VIRTUAL"))
            parts.append(column.isNullable ? "NULL" : "NOT NULL")
        } else {
            parts.append(column.isNullable && column.identity == nil ? "NULL" : "NOT NULL")
            if column.identity == nil, let clause = defaultClause(column.defaultExpression) { parts.append(clause) }
        }
        if isInvisible { parts.append("INVISIBLE") }
        if column.identity != nil, column.computedExpression?.isEmpty ?? true { parts.append("AUTO_INCREMENT") }
        if let comment = column.comment, !comment.isEmpty { parts.append("COMMENT " + Text.scriptLiteral(comment, noBackslashEscapes: noBackslashEscapes)) }
        return parts.joined(separator: " ")
    }

    /// What follows NOT NULL for a default: `DEFAULT 'x'`, `DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP`,
    /// `DEFAULT (uuid())` (an expression that isn’t a literal goes in parentheses, as MySQL needs), or `ON UPDATE …`
    /// alone; nil without one.
    static func defaultClause(_ expression: String?) -> String? {
        guard let expression = expression?.trimmingCharacters(in: .whitespacesAndNewlines), !expression.isEmpty else { return nil }
        let (value, onUpdate) = splitOnUpdate(expression)
        var parts: [String] = []
        if !value.isEmpty {
            let isBare = isLiteral(value) || MySQLCatalogColumns.isTimestampFunction(value) || value.uppercased() == "NULL"
            parts.append("DEFAULT " + (isBare ? value : Text.parenthesized(value)))
        }
        if let onUpdate { parts.append("ON UPDATE " + onUpdate) }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// A default split into its value and what `ON UPDATE` sets ("CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP" →
    /// ("CURRENT_TIMESTAMP", "CURRENT_TIMESTAMP")); quotes are skipped, so a literal holding the words stays whole.
    static func splitOnUpdate(_ expression: String) -> (value: String, onUpdate: String?) {
        let scalars = expression.unicodeScalars
        var index = scalars.startIndex
        var depth = 0
        var startsWord = true
        while index < scalars.endIndex {
            let scalar = scalars[index]
            if scalar == "'" || scalar == "\"" || scalar == "`" {
                index = MySQLCreateStatement.skipQuoted(expression, from: index)
                startsWord = false
                continue
            }
            if scalar == "(" { depth += 1 } else if scalar == ")" { depth -= 1 }
            if depth == 0, startsWord {
                let rest = String(scalars[index...])
                if rest.uppercased().hasPrefix("ON UPDATE ") {
                    return (String(scalars[..<index]).trimmingCharacters(in: .whitespaces), String(rest.dropFirst("ON UPDATE ".count)).trimmingCharacters(in: .whitespaces))
                }
            }
            startsWord = scalar == " " || ("\t"..."\r").contains(scalar)
            index = scalars.index(after: index)
        }
        return (expression, nil)
    }

    /// Whether a default is a literal MySQL takes bare after DEFAULT: a quoted string (with an introducer or N), a
    /// number, TRUE or FALSE, `b'0101'`, `x'0A'`, `0x0A` or `0b101`.
    static func isLiteral(_ text: String) -> Bool {
        let value = text.trimmingCharacters(in: .whitespaces)
        if MySQLCatalogColumns.isNumber(value) { return true }
        let upper = value.uppercased()
        if upper == "TRUE" || upper == "FALSE" { return true }
        if upper.hasPrefix("0X"), value.count > 2, value.dropFirst(2).unicodeScalars.allSatisfy(\.properties.isASCIIHexDigit) { return true }
        if upper.hasPrefix("0B"), value.count > 2, value.dropFirst(2).allSatisfy({ $0 == "0" || $0 == "1" }) { return true }
        var body = value.unicodeScalars[...]
        if body.first == "_" { body = body.drop { $0 != "'" && $0 != "\"" } }
        if let first = body.first, "nNbBxX".unicodeScalars.contains(first), body.dropFirst().first == "'" { body = body.dropFirst() }
        guard let open = body.first, open == "'" || open == "\"" else { return false }
        let literal = String(body)
        return MySQLCreateStatement.quotedEnd(literal, from: literal.startIndex) == literal.endIndex
    }

    /// A column as a draft that writes it back as it is (for MODIFY and moves).
    static func draft(of column: RelationalColumnInfo) -> RelationalColumnDraft {
        RelationalColumnDraft(name: column.name, type: column.type.name, isNullable: column.isNullable,
                              defaultExpression: column.computedExpression == nil ? column.defaultExpression : nil,
                              identity: column.identity == .none ? nil : RelationalColumnDraft.Identity(isAlways: false),
                              computedExpression: column.computedExpression, isPersisted: column.isPersisted, collation: column.collation,
                              comment: column.comment)
    }

    // MARK: Tables

    /// CREATE TABLE with the columns and comment. An AUTO_INCREMENT column must be a key, so the first one becomes the
    /// primary key; add other keys afterwards (or use `MySQLTableDraft`, which writes the whole table at once).
    static func createTable(_ object: RelationalObjectRef, columns: [RelationalColumnDraft], comment: String, server: MySQLServerInfo?) -> [String] {
        var lines = columns.map { columnDefinition($0, server: server) }
        if let identity = columns.first(where: { $0.identity != nil && ($0.computedExpression?.isEmpty ?? true) }) {
            lines.append("PRIMARY KEY (" + Text.quote(identity.name) + ")")
        }
        var statement = "CREATE TABLE \(Text.qualified(object)) (\n  " + lines.joined(separator: ",\n  ") + "\n)"
        let trimmed = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { statement += " COMMENT = " + Text.scriptLiteral(trimmed, noBackslashEscapes: Text.noBackslashEscapes(server)) }
        return [statement]
    }

    /// ALTER TABLE … ADD COLUMN, letting MySQL pick the fastest way (instant where it can). An AUTO_INCREMENT column
    /// gets a unique key, since MySQL needs one on it.
    static func addColumn(_ column: RelationalColumnDraft, to object: RelationalObjectRef, server: MySQLServerInfo?) -> [String] {
        var statement = "ALTER TABLE \(Text.qualified(object)) ADD COLUMN " + columnDefinition(column, server: server)
        if column.identity != nil, column.computedExpression?.isEmpty ?? true {
            let name = Text.quote(column.name)
            statement += ", ADD UNIQUE KEY \(name) (\(name))"
        }
        return [statement]
    }

    /// ALTER TABLE … DROP COLUMN. MySQL takes the column out of its indexes by itself (`cascade` changes nothing), and
    /// refuses while a foreign key uses it.
    static func dropColumn(_ name: String, from object: RelationalObjectRef) -> [String] {
        ["ALTER TABLE \(Text.qualified(object)) DROP COLUMN \(Text.quote(name))"]
    }

    // MARK: Indexes

    /// An index part as CREATE INDEX writes it: `` `name` DESC ``, a prefix as given (`` `body`(100) ``), or an
    /// expression in parentheses (8.0.13).
    static func indexPart(_ key: RelationalIndexKey) -> String {
        var text: String
        if key.isExpression {
            let expression = key.column.trimmingCharacters(in: .whitespacesAndNewlines)
            text = isPrefixPart(expression) ? expression : "(" + expression + ")"
        } else {
            text = Text.quote(key.column)
        }
        if key.isDescending { text += " DESC" }
        return text
    }

    /// Whether an expression key is a column prefix as MySQL writes one: `` `body`(100) `` or `body(100)`.
    static func isPrefixPart(_ text: String) -> Bool {
        let scalars = text.unicodeScalars
        guard scalars.last == ")", let open = scalars.lastIndex(of: "(") else { return false }
        let number = scalars[scalars.index(after: open)...].dropLast()
        guard !number.isEmpty, number.allSatisfy({ ("0"..."9").contains($0) }) else { return false }
        let name = String(scalars[..<open])
        if name.unicodeScalars.first == "`" { return MySQLCreateStatement.quotedEnd(name, from: name.startIndex) == name.endIndex }
        return !name.isEmpty && name.unicodeScalars.allSatisfy { $0 == "_" || $0 == "$" || $0.properties.isAlphabetic || $0.properties.numericType != nil }
    }

    /// The words an index’s kind starts with: "UNIQUE ", "FULLTEXT ", "SPATIAL ", MariaDB’s "VECTOR " (offered only on
    /// MariaDB 11.7 and later) or none.
    static func indexKindWords(method: String, isUnique: Bool) -> String {
        switch method.uppercased() {
        case "FULLTEXT": "FULLTEXT "
        case "SPATIAL": "SPATIAL "
        case "VECTOR": "VECTOR "
        default: isUnique ? "UNIQUE " : ""
        }
    }

    /// The options after an index’s parts: `USING BTREE|HASH`, `KEY_BLOCK_SIZE`, `WITH PARSER`, `COMMENT`, `INVISIBLE`.
    /// The draft’s options take "KEY_BLOCK_SIZE", "WITH PARSER" (a FULLTEXT index’s parser) and "INVISIBLE" (any value).
    static func indexOptions(_ index: RelationalIndexDraft, server: MySQLServerInfo?) -> String {
        var options: [String] = []
        let method = index.method.uppercased()
        if method == "BTREE" || method == "HASH" { options.append("USING " + method) }
        for (key, value) in index.options.sorted(by: { $0.key < $1.key }) {
            switch key.uppercased() {
            case "KEY_BLOCK_SIZE": options.append("KEY_BLOCK_SIZE = " + value)
            case "WITH PARSER", "PARSER": options.append("WITH PARSER " + value)
            default: break
            }
        }
        if let comment = index.comment, !comment.isEmpty {
            options.append("COMMENT " + Text.scriptLiteral(comment, noBackslashEscapes: Text.noBackslashEscapes(server)))
        }
        if index.options.keys.contains(where: { $0.uppercased() == "INVISIBLE" }) { options.append(isMariaDBServer(server) ? "IGNORED" : "INVISIBLE") }
        return options.joined(separator: " ")
    }

    /// Why MySQL can’t make an index as drafted, in a sentence; nil when it can.
    static func indexProblem(_ index: RelationalIndexDraft, server: MySQLServerInfo? = nil) -> String? {
        let name = mySQLOrMariaDB(server)
        if let problem = MySQLQuoting.nameProblem(index.name, server: server) ?? index.comment.flatMap({ MySQLQuoting.commentProblem($0, server: server) }) {
            return problem
        }
        if let predicate = index.predicate, !predicate.trimmingCharacters(in: .whitespaces).isEmpty {
            return "\(name) indexes can’t have a WHERE condition, so the index “\(index.name)” wasn’t made."
        }
        if !index.includedColumns.isEmpty { return "\(name) indexes can’t include columns that aren’t keys, so the index “\(index.name)” wasn’t made." }
        if index.keys.isEmpty { return "Choose at least one column for the index “\(index.name)”." }
        if index.keys.contains(where: { Text.hasLostCharacters($0.column) }) {
            return "\(name) doesn’t give back the emoji in the index “\(index.name)” (shown as \u{FFFD}): type its expression again."
        }
        return nil
    }

    /// CREATE INDEX of the draft’s kind (BTREE, HASH, FULLTEXT or SPATIAL), with prefixes, descending and expression
    /// parts; built without blocking writes when the draft asks (`ALGORITHM=INPLACE LOCK=NONE`, which FULLTEXT and
    /// SPATIAL indexes can’t do, so they block writes instead).
    static func createIndex(_ index: RelationalIndexDraft, on object: RelationalObjectRef, server: MySQLServerInfo?) -> [String] {
        if let problem = indexProblem(index, server: server) ?? MariaDBDDL.indexProblem(index, server: server) { return [refusal(problem)] }
        var statement = "CREATE " + indexKindWords(method: index.method, isUnique: index.isUnique) + "INDEX \(Text.quote(index.name)) ON "
            + Text.qualified(object) + " (" + index.keys.map(indexPart).joined(separator: ", ") + ")"
        let options = indexOptions(index, server: server)
        if !options.isEmpty { statement += " " + options }
        if index.isOnline, index.method.uppercased() != "VECTOR" {
            let blocks = ["FULLTEXT", "SPATIAL"].contains(index.method.uppercased())
            statement += blocks ? " ALGORITHM = INPLACE LOCK = SHARED" : " ALGORITHM = INPLACE LOCK = NONE"
        }
        return [statement]
    }

    /// An index as an ALTER TABLE clause writes it: `ADD [UNIQUE|FULLTEXT|SPATIAL] INDEX `name` (…) …`.
    static func addIndexClause(_ index: RelationalIndexDraft, server: MySQLServerInfo?) -> String {
        var clause = "ADD " + indexKindWords(method: index.method, isUnique: index.isUnique) + "INDEX \(Text.quote(index.name)) ("
            + index.keys.map(indexPart).joined(separator: ", ") + ")"
        let options = indexOptions(index, server: server)
        if !options.isEmpty { clause += " " + options }
        return clause
    }

    // MARK: Constraints

    /// Why MySQL can’t add a constraint as drafted, in a sentence; nil when it can.
    static func constraintProblem(_ constraint: RelationalConstraintDraft, server: MySQLServerInfo? = nil) -> String? {
        let name = mySQLOrMariaDB(server)
        if let problem = MySQLQuoting.nameProblem(constraint.name, server: server) { return problem }
        switch constraint.kind {
        case .exclusion: return "\(name) has no exclusion constraints."
        case .notNull: return "Make the column NOT NULL by changing the column itself."
        case .default where constraint.columns.count != 1: return "A default belongs to one column."
        case .foreignKey where constraint.foreignKey == nil: return "Choose the table the foreign key points at."
        case .check where (constraint.expression?.trimmingCharacters(in: .whitespaces).isEmpty ?? true): return "Enter the check’s condition."
        default: break
        }
        if constraint.isDeferrable { return "\(name) checks constraints at once; they can’t be deferred." }
        if constraint.kind != .check, constraint.kind != .default, constraint.columns.isEmpty { return "Choose the constraint’s columns." }
        if Text.hasLostCharacters(constraint.expression) {
            return "\(name) doesn’t give back the emoji in “\(constraint.name)” (shown as \u{FFFD}): type its condition again."
        }
        return nil
    }

    /// The name a constraint was given, as it is; empty for none, when MySQL makes one up.
    static func givenName(_ constraint: RelationalConstraintDraft) -> String {
        constraint.name.allSatisfy(\.isWhitespace) ? "" : constraint.name
    }

    /// A constraint as an ALTER TABLE clause writes it (`ADD CONSTRAINT `fk` FOREIGN KEY …`, `ADD PRIMARY KEY …`,
    /// `ALTER COLUMN … SET DEFAULT …` for a default).
    static func constraintClause(_ constraint: RelationalConstraintDraft, table: RelationalObjectRef) -> String {
        let name = givenName(constraint)
        let named = name.isEmpty ? "" : "CONSTRAINT \(Text.quote(name)) "
        let columns = constraint.columns.map(Text.quote).joined(separator: ", ")
        switch constraint.kind {
        case .primaryKey:
            return "ADD PRIMARY KEY (\(columns))"
        case .unique:
            return "ADD " + named + "UNIQUE KEY " + (name.isEmpty ? "" : Text.quote(name) + " ") + "(\(columns))"
        case .foreignKey:
            guard let target = constraint.foreignKey else { return "" }
            let reference = target.table.database.isEmpty || target.table.database.caseInsensitiveCompare(table.database) == .orderedSame
                ? Text.quote(target.table.name) : Text.qualified(target.table)
            var clause = "ADD " + named + "FOREIGN KEY (\(columns)) REFERENCES \(reference) (" + target.columns.map(Text.quote).joined(separator: ", ") + ")"
            if let onDelete = constraint.onDelete { clause += " ON DELETE " + onDelete.rawValue }
            if let onUpdate = constraint.onUpdate { clause += " ON UPDATE " + onUpdate.rawValue }
            return clause
        case .check:
            return "ADD " + named + "CHECK " + Text.parenthesized(constraint.expression ?? "")
        case .default:
            let value = constraint.expression?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let bare = isLiteral(value) || MySQLCatalogColumns.isTimestampFunction(value) || value.uppercased() == "NULL"
            return "ALTER COLUMN \(Text.quote(constraint.columns.first ?? "")) SET DEFAULT " + (bare ? value : Text.parenthesized(value))
        case .exclusion, .notNull:
            return ""
        }
    }

    /// ALTER TABLE … ADD for a key, foreign key, check or default. A foreign key that doesn’t check existing rows is
    /// added with `FOREIGN_KEY_CHECKS` off for the statement, which also lets MySQL add it in place.
    static func addConstraint(_ constraint: RelationalConstraintDraft, to object: RelationalObjectRef, server: MySQLServerInfo? = nil) -> [String] {
        if let problem = constraintProblem(constraint, server: server) { return [refusal(problem)] }
        let statement = "ALTER TABLE \(Text.qualified(object)) " + constraintClause(constraint, table: object)
        if constraint.kind == .foreignKey, !constraint.checksExistingRows {
            return ["SET FOREIGN_KEY_CHECKS = 0", statement, "SET FOREIGN_KEY_CHECKS = 1"]
        }
        return [statement]
    }

    /// The statement that adds an existing constraint again (for Script As and scripts): `ALTER TABLE … ADD CONSTRAINT …`.
    static func addConstraintClause(_ constraint: RelationalConstraint, to table: RelationalObjectRef) -> String {
        switch constraint.kind {
        case .check:
            let base = "ALTER TABLE \(Text.qualified(table)) ADD CONSTRAINT \(Text.quote(constraint.name)) CHECK " + Text.parenthesized(constraint.definition)
            return constraint.isEnabled ? base : base + " NOT ENFORCED"
        case .primaryKey:
            return "ALTER TABLE \(Text.qualified(table)) ADD " + constraint.definition
        case .unique:
            return "ALTER TABLE \(Text.qualified(table)) ADD " + constraint.definition
        default:
            return "ALTER TABLE \(Text.qualified(table)) ADD CONSTRAINT \(Text.quote(constraint.name)) " + constraint.definition
        }
    }

    /// The clause that drops a constraint of a known kind: `DROP PRIMARY KEY`, `DROP INDEX` for a unique key,
    /// `DROP FOREIGN KEY`, `DROP CHECK`, or `DROP CONSTRAINT` (8.0.19) when the kind isn’t known.
    static func dropConstraintClause(_ name: String, kind: RelationalConstraint.Kind?, server: MySQLServerInfo?) -> String {
        switch kind {
        case .primaryKey?: return "DROP PRIMARY KEY"
        case .unique?: return "DROP INDEX \(Text.quote(name))"
        case .foreignKey?: return "DROP FOREIGN KEY \(Text.quote(name))"
        case .check?: return isMariaDBServer(server) ? "DROP CONSTRAINT \(Text.quote(name))" : "DROP CHECK \(Text.quote(name))"
        default:
            if name == "PRIMARY" { return "DROP PRIMARY KEY" }
            if isMariaDBServer(server) { return "DROP CONSTRAINT \(Text.quote(name))" }
            return (server?.isAtLeast(8, 0, 19) ?? true) ? "DROP CONSTRAINT \(Text.quote(name))" : "DROP FOREIGN KEY \(Text.quote(name))"
        }
    }

    // MARK: Drops, renames, truncation and comments

    /// The DROP for any kind of object MySQL has. CASCADE changes nothing in MySQL, so `cascade` is ignored.
    static func drop(_ item: RelationalDropTarget, server: MySQLServerInfo?) -> [String] {
        switch item {
        case .object(let ref, let kind):
            switch kind {
            case .table, .partitionedTable: return ["DROP TABLE \(Text.qualified(ref))"]
            case .view: return ["DROP VIEW \(Text.qualified(ref))"]
            case .sequence where isMariaDBServer(server): return ["DROP SEQUENCE \(Text.qualified(ref))"]
            default: return [refusal("\(mySQLOrMariaDB(server)) has no \(kind.displayName.lowercased())s.")]
            }
        case .routine(let routine):
            return ["DROP \(routine.kind == .procedure ? "PROCEDURE" : "FUNCTION") \(Text.qualified(routine.database, routine.name))"]
        case .index(let table, let name):
            return [dropIndex(name, on: table)]
        case .constraint(let table, let name):
            return ["ALTER TABLE \(Text.qualified(table)) " + dropConstraintClause(name, kind: nil, server: server)]
        case .trigger(let table, let name):
            return ["DROP TRIGGER \(Text.qualified(table.database, name))"]
        case .schema(_, let name):
            return [refusal("\(mySQLOrMariaDB(server)) has no schemas inside a database, so “\(name)” can’t be dropped.")]
        case .database(let name):
            return ["DROP DATABASE \(Text.quote(name))"]
        case .other(let kind, let database, _, let name, let parent):
            let place = database ?? parent?.database ?? ""
            switch MySQLExplorerKind(rawValue: kind) {
            case .event?: return ["DROP EVENT \(Text.qualified(place, name))"]
            case .database?: return ["DROP DATABASE \(Text.quote(name))"]
            case .table?: return ["DROP TABLE \(Text.qualified(place, name))"]
            case .view?: return ["DROP VIEW \(Text.qualified(place, name))"]
            case .storedProcedure?: return ["DROP PROCEDURE \(Text.qualified(place, name))"]
            case .function?: return ["DROP FUNCTION \(Text.qualified(place, name))"]
            case .trigger?: return ["DROP TRIGGER \(Text.qualified(place, name))"]
            case .user?: return ["DROP USER " + name]
            case .role?: return ["DROP ROLE " + name]
            case .index?:
                guard let parent else { break }
                return [dropIndex(name, on: parent)]
            case .foreignKey?:
                guard let parent else { break }
                return ["ALTER TABLE \(Text.qualified(parent)) DROP FOREIGN KEY \(Text.quote(name))"]
            case .checkConstraint?:
                guard let parent else { break }
                return ["ALTER TABLE \(Text.qualified(parent)) " + dropConstraintClause(name, kind: .check, server: server)]
            case .sequence? where isMariaDBServer(server):
                return ["DROP SEQUENCE \(Text.qualified(place, name))"]
            case .column?:
                guard let parent else { break }
                return dropColumn(name, from: parent)
            case .partition?:
                guard let parent else { break }
                return ["ALTER TABLE \(Text.qualified(parent)) DROP PARTITION \(Text.quote(name))"]
            default:
                break
            }
            return [refusal("PuggleDB can’t drop a \(kind) on \(mySQLOrMariaDB(server)).")]
        }
    }

    /// DROP INDEX, or ALTER TABLE … DROP PRIMARY KEY for the primary key.
    static func dropIndex(_ name: String, on table: RelationalObjectRef) -> String {
        name == "PRIMARY" ? "ALTER TABLE \(Text.qualified(table)) DROP PRIMARY KEY" : "DROP INDEX \(Text.quote(name)) ON \(Text.qualified(table))"
    }

    /// RENAME TABLE, for a table or a view (an instant change); MySQL can’t rename other kinds this way.
    static func rename(_ object: RelationalObjectRef, kind: RelationalObjectKind, to name: String, server: MySQLServerInfo? = nil) -> [String] {
        guard kind == .table || kind == .view || kind == .partitionedTable else {
            return [refusal("\(mySQLOrMariaDB(server)) can’t rename a \(kind.displayName.lowercased()).")]
        }
        let target = RelationalObjectRef(database: object.database, schema: "", name: name)
        return naming(name, server: server) { ["RENAME TABLE \(Text.qualified(object)) TO \(Text.qualified(target))"] }
    }

    /// TRUNCATE TABLE for each (it takes no options in MySQL).
    static func truncate(_ objects: [RelationalObjectRef]) -> [String] {
        objects.map { "TRUNCATE TABLE \(Text.qualified($0))" }
    }

    /// Sets (or with empty text, removes) a comment: a table’s with ALTER TABLE, a routine’s with ALTER PROCEDURE or
    /// ALTER FUNCTION, an event’s with ALTER EVENT. A column’s comment is part of its definition, so it changes through
    /// `plan([.setComment(column:text:)], for:)`, which knows the rest of it; views, indexes and databases have no
    /// comments that can be changed this way.
    static func setComment(_ text: String, on target: RelationalDefinitionTarget, server: MySQLServerInfo?) -> [String] {
        if let problem = MySQLQuoting.commentProblem(text, server: server) { return [refusal(problem)] }
        let literal = Text.scriptLiteral(text, noBackslashEscapes: Text.noBackslashEscapes(server))
        switch target {
        case .object(let ref, let kind) where kind == .table || kind == .partitionedTable:
            return ["ALTER TABLE \(Text.qualified(ref)) COMMENT = " + literal]
        case .routine(let routine):
            return ["ALTER \(routine.kind == .procedure ? "PROCEDURE" : "FUNCTION") \(Text.qualified(routine.database, routine.name)) COMMENT " + literal]
        case .other(let kind, let database, _, let name, let parent) where kind == MySQLExplorerKind.event.rawValue:
            return ["ALTER EVENT \(Text.qualified(database ?? parent?.database ?? "", name)) COMMENT " + literal]
        case .other(let kind, _, _, _, _) where kind == MySQLExplorerKind.column.rawValue:
            return [refusal("A column’s comment is part of its definition: change it in the table’s structure.")]
        case .object(_, .view):
            return [refusal("\(mySQLOrMariaDB(server)) views have no comments.")]
        default:
            return [refusal("\(mySQLOrMariaDB(server)) can’t keep a comment on this.")]
        }
    }

    // MARK: Databases

    /// CREATE DATABASE (MySQL’s schema), with options by name: "CHARACTER SET" (or "CHARSET"), "COLLATE" and
    /// "ENCRYPTION" ("Y" or "N").
    static func createDatabase(_ name: String, options: [String: String], server: MySQLServerInfo? = nil) -> [String] {
        var statement = "CREATE DATABASE \(Text.quote(name))"
        for (key, value) in options.sorted(by: { $0.key < $1.key }) {
            let trimmed = value.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            switch key.uppercased() {
            case "CHARACTER SET", "CHARSET": statement += " CHARACTER SET " + trimmed
            case "COLLATE", "COLLATION": statement += " COLLATE " + trimmed
            case "ENCRYPTION": statement += " ENCRYPTION " + Text.literal(trimmed.uppercased())
            default: break
            }
        }
        return naming(name, server: server) { [statement] }
    }
}
