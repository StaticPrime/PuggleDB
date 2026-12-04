import Foundation

/// MySQL’s type names, as `information_schema.COLUMNS.COLUMN_TYPE` writes them ("int unsigned", "varchar(40)",
/// "enum('a','b')", "datetime(6)"), and how their values behave in PuggleDB.
enum MySQLCatalogTypeNames {
    /// A type name’s base, in lower case: "int" for "int unsigned", "varchar" for "varchar(40)", "point" for
    /// "point SRID 4326", "double precision" for itself.
    static func baseType(_ name: String) -> String {
        let lower = name.lowercased().trimmingCharacters(in: .whitespaces)
        if lower.hasPrefix("double precision") { return "double precision" }
        if lower.hasPrefix("national ") { return baseType(String(lower.dropFirst("national ".count))) }
        let end = lower.firstIndex { $0 == "(" || $0 == " " } ?? lower.endIndex
        return String(lower[..<end])
    }

    /// How a base type’s values behave. TINYINT(1) (MySQL’s BOOLEAN) stays an integer, since it can hold any small
    /// number; BIT is a bit string; SET, a list of labels, is shown as its text.
    static func category(ofBase base: String) -> RelationalValueCategory {
        switch base {
        case "tinyint", "smallint", "mediumint", "int", "integer", "bigint", "year", "bool", "boolean", "serial": .integer
        case "decimal", "numeric", "dec", "fixed": .decimal
        case "float", "double", "real", "double precision": .floatingPoint
        case "bit": .bitString
        case "char", "varchar", "tinytext", "text", "mediumtext", "longtext", "nchar", "nvarchar", "character", "long": .text
        case "binary", "varbinary", "tinyblob", "blob", "mediumblob", "longblob": .binary
        case "date": .date
        case "time": .time
        case "datetime", "timestamp": .timestamp
        case "json": .json
        case "enum": .enumeration
        case "geometry", "point", "linestring", "polygon", "multipoint", "multilinestring", "multipolygon", "geometrycollection", "geomcollection": .spatial
        case "vector": .vector
        default: .other
        }
    }

    /// A column’s type as PuggleDB shares it, read by the values layer so a table’s columns and a result’s agree (the
    /// same names, categories and `nativeID`, with an ENUM’s labels), and with ` SRID n` after a spatial type that has
    /// one, so the column’s whole definition travels with it.
    static func columnType(_ columnType: String, collation: String? = nil, srid: UInt32? = nil) -> RelationalColumnType {
        var type = MySQLValueCodec.columnType(forTypeName: columnType, collation: collation)
        if let srid, type.category == .spatial, !type.name.lowercased().contains(" srid ") { type.name += " SRID \(srid)" }
        return type
    }

    /// An ENUM’s or SET’s name with its labels written for a session that reads backslashes as text
    /// (`NO_BACKSLASH_ESCAPES`), where MySQL’s own name for it (escaped in every `sql_mode`) would mean other labels:
    /// `enum('a\\b')` there is a label with two backslashes. Other names, and names for other sessions, stay as they are.
    static func sessionName(_ name: String, noBackslashEscapes: Bool) -> String {
        guard noBackslashEscapes, let info = MySQLTypeInfo(typeName: name), info.kind == .enumeration || info.kind == .set, let labels = info.labels,
              labels.contains(where: { $0.unicodeScalars.contains { ["\\", "\u{0}", "\n", "\r", "\u{1A}"].contains($0) } }) else { return name }
        return (info.kind == .enumeration ? "enum(" : "set(") + labels.map { MySQLQuoting.string($0, backslashEscapes: false) }.joined(separator: ",") + ")"
    }

    /// The labels an ENUM or SET type lists: `enum('new','it''s done')` → ["new", "it's done"].
    static func labels(in columnType: String) -> [String] {
        let scalars = columnType.unicodeScalars
        guard let open = scalars.firstIndex(of: "("), let close = scalars.lastIndex(of: ")"), open < close else { return [] }
        var labels: [String] = []
        var index = scalars.index(after: open)
        while index < close {
            guard scalars[index] == "'" else {
                index = scalars.index(after: index)
                continue
            }
            let end = MySQLCreateStatement.skipQuoted(columnType, from: index)
            labels.append(MySQLQuoting.unquoted(String(scalars[index..<end])))
            index = end
        }
        return labels
    }

    /// The `SRID n` a type name carries, and the name without it: ("point", 4326) for "point SRID 4326".
    static func splitSRID(_ name: String) -> (type: String, srid: String?) {
        guard let range = name.range(of: " srid ", options: .caseInsensitive) else { return (name, nil) }
        let number = name[range.upperBound...].trimmingCharacters(in: .whitespaces)
        return (String(name[..<range.lowerBound]).trimmingCharacters(in: .whitespaces), number.isEmpty ? nil : number)
    }

    /// Whether a type’s values have a character set (and so a collation).
    static func hasCharacterSet(_ base: String) -> Bool {
        ["char", "varchar", "tinytext", "text", "mediumtext", "longtext", "enum", "set", "nchar", "nvarchar", "character"].contains(base)
    }

    /// The character set a collation belongs to: "utf8mb4" for "utf8mb4_0900_ai_ci". MySQL’s character set names have
    /// no underscores, so it’s what comes before the first one.
    static func characterSet(ofCollation collation: String) -> String {
        String(collation.prefix { $0 != "_" })
    }
}

/// Columns read from `information_schema.COLUMNS`.
enum MySQLCatalogColumns {
    /// A column and its facts from a row of `MySQLCatalogSQL.columns`. With `line`, what the table’s `SHOW CREATE TABLE` writes
    /// for it after its name (`MySQLCreateStatement.columnLines`), a default `information_schema` gives with “?” for characters
    /// past U+FFFF is read whole from there, and an expression it garbles is marked where characters were lost
    /// (`MySQLCatalogText.expression`).
    static func column(_ row: MySQLCatalogRow, database: String, references: RelationalForeignKeyTarget? = nil, line: String? = nil,
                       server: MySQLServerInfo?) throws -> (column: RelationalColumnInfo, facts: MySQLColumnFacts) {
        let name = try row.text("name")
        let isMariaDB = isMariaDBServer(server)
        // MariaDB keeps JSON as LONGTEXT checked by json_valid (`is_json`): it’s shown, and written back, as JSON.
        let isMariaDBJSON = isMariaDB && row.bool("is_json")
        let columnType = isMariaDBJSON ? "json" : row.optional("column_type") ?? row.optional("data_type") ?? ""
        let dataType = isMariaDBJSON ? "json" : (row.optional("data_type") ?? MySQLCatalogTypeNames.baseType(columnType)).lowercased()
        let collation = isMariaDBJSON ? nil : row.optional("collation", emptyIsNil: true)
        let extra = row.optional("extra") ?? ""
        let lowerExtra = extra.lowercased()
        let srid = row.optional("srs_id").flatMap { UInt32($0) }
        var type = MySQLCatalogTypeNames.columnType(columnType, collation: collation, srid: srid)
        if isMariaDB, type.category == .other, let category = MariaDBTypes.category(of: type.name) { type.category = category }
        type.name = MySQLCatalogTypeNames.sessionName(type.name, noBackslashEscapes: MySQLCatalogText.noBackslashEscapes(server))
        let isNullable = row.bool("is_nullable")
        let generation: MySQLColumnFacts.Generation? = lowerExtra.contains("stored generated") ? .stored
            : lowerExtra.contains("virtual generated") ? .virtual : nil
        let rawDefault = row.optional("column_default")
        // MariaDB writes a default as SQL: a literal quoted ('US'), a number or b'0' bare, NULL as the word, and an
        // expression as it is (current_timestamp(), nextval(`db`.`s`)); MySQL marks an expression DEFAULT_GENERATED.
        let mariaDBDefault = isMariaDB ? MariaDBDefault(rawDefault) : nil
        let hasExpressionDefault = mariaDBDefault?.isExpression ?? lowerExtra.contains("default_generated")
        let onUpdate = onUpdateValue(extra)
        var defaultValue = mariaDBDefault.map(\.value) ?? (hasExpressionDefault ? rawDefault.map(MySQLCatalogText.unescapedExpression) : rawDefault)
        let isAutoIncrement = lowerExtra.contains("auto_increment")
        let isInvisible = lowerExtra.split(separator: " ").contains("invisible")
        var generationExpression = row.optional("generation_expression", emptyIsNil: true).map(MySQLCatalogText.unescapedExpression)
        // A MariaDB system-versioned table’s period columns: GENERATED ALWAYS AS ROW START and ROW END.
        let systemTime = isMariaDB ? generationExpression.flatMap { MySQLColumnFacts.SystemTime(rawValue: $0.uppercased()) } : nil
        // `information_schema` writes these in utf8mb3, which loses emoji: a default `SHOW CREATE TABLE` writes whole, in
        // hexadecimal (MariaDB: quoted), and expressions it loses too, which are marked so they aren’t written back.
        var hexadecimalDefault: String?
        if let line, isMariaDB {
            if let expression = generationExpression, systemTime == nil {
                generationExpression = MySQLCatalogText.expression(expression, shown: MySQLCreateStatement.parenthesized(after: " GENERATED ALWAYS AS ", in: line))
            }
            if let value = defaultValue, !hasExpressionDefault, value.unicodeScalars.contains("?"), let whole = MariaDBDefault.quotedDefault(in: line),
               MySQLQuoting.isSameText(String(String.UnicodeScalarView(whole.unicodeScalars.map { $0.value > 0xFFFF ? "?" : $0 })), value) {
                defaultValue = whole
            }
        } else if let line {
            if let expression = generationExpression {
                generationExpression = MySQLCatalogText.expression(expression, shown: MySQLCreateStatement.parenthesized(after: " GENERATED ALWAYS AS ", in: line))
            }
            if let value = defaultValue, hasExpressionDefault {
                defaultValue = MySQLCatalogText.expression(value, shown: MySQLCreateStatement.parenthesized(after: " DEFAULT ", in: line))
            } else if let value = defaultValue, value.unicodeScalars.contains("?"), MySQLCatalogTypeNames.hasCharacterSet(dataType),
                      let bytes = MySQLCreateStatement.hexadecimalDefault(in: line) {
                if let whole = wholeDefault(value, bytes: bytes, characterSet: row.optional("character_set", emptyIsNil: true)) {
                    defaultValue = whole
                } else {
                    // MySQL reads the bytes back in the column’s character set.
                    hexadecimalDefault = "0x" + bytes.map { String(format: "%02X", $0) }.joined()
                }
            }
        }
        let defaultExpression = hexadecimalDefault
            ?? Self.defaultExpression(defaultValue, isExpression: hasExpressionDefault, onUpdate: onUpdate, category: type.category,
                                      isNullable: isNullable, isGenerated: generation != nil, noBackslashEscapes: MySQLCatalogText.noBackslashEscapes(server))
        let lowerType = columnType.lowercased()
        let column = RelationalColumnInfo(
            name: name, position: row.int("position") ?? 0, type: type, isNullable: isNullable, defaultExpression: defaultExpression,
            identity: isAutoIncrement ? .byDefault : .none, computedExpression: generation == nil ? nil : generationExpression,
            isPersisted: generation == .stored, isHidden: isInvisible, collation: collation,
            comment: row.optional("comment", emptyIsNil: true),
            // MariaDB adds a system-versioned table’s ROW END column to its keys; rows are still found by the rest.
            isPrimaryKey: row.optional("column_key") == "PRI" && systemTime != .rowEnd, references: references)
        let facts = MySQLColumnFacts(
            name: name, dataType: dataType, columnType: columnType, characterSet: row.optional("character_set", emptyIsNil: true),
            isUnsigned: lowerType.contains(" unsigned"), isZerofill: lowerType.contains(" zerofill"), isAutoIncrement: isAutoIncrement,
            isInvisible: isInvisible, generation: generation, defaultValue: defaultValue, hasExpressionDefault: hasExpressionDefault, onUpdate: onUpdate,
            srid: srid, key: row.optional("column_key") ?? "", extra: extra, systemTime: systemTime)
        return (column, facts)
    }

    /// What `ON UPDATE` sets a column to, from its `EXTRA`: "CURRENT_TIMESTAMP(3)" for
    /// "DEFAULT_GENERATED on update CURRENT_TIMESTAMP(3)".
    static func onUpdateValue(_ extra: String) -> String? {
        guard let range = extra.range(of: "on update ", options: .caseInsensitive) else { return nil }
        let value = extra[range.upperBound...].prefix { !$0.isWhitespace }
        return value.isEmpty ? nil : String(value)
    }

    /// Whether an expression default is one of the timestamp functions MySQL takes bare after DEFAULT
    /// (`CURRENT_TIMESTAMP`, `CURRENT_TIMESTAMP(3)`, `NOW()`, `LOCALTIME`…).
    static func isTimestampFunction(_ expression: String) -> Bool {
        let text = expression.trimmingCharacters(in: .whitespaces).lowercased()
        let name = text.prefix { $0.isLetter || $0 == "_" }
        guard ["current_timestamp", "now", "localtime", "localtimestamp"].contains(String(name)) else { return false }
        let rest = text.dropFirst(name.count)
        if rest.isEmpty { return true }
        guard rest.hasPrefix("("), rest.hasSuffix(")") else { return false }
        return rest.dropFirst().dropLast().allSatisfy(\.isNumber)
    }

    /// The text that follows DEFAULT in the column’s definition, as `defaultExpression` carries it: a literal written
    /// for its type (`'new'`, `0.00`, `b'101'`, `0x616263`), a timestamp function, an expression in parentheses, and
    /// then `ON UPDATE …` when the column has one (`NULL ON UPDATE CURRENT_TIMESTAMP` for a nullable column without a
    /// default, `ON UPDATE …` alone for one that can’t be NULL). Nil without a default.
    static func defaultExpression(_ value: String?, isExpression: Bool, onUpdate: String?, category: RelationalValueCategory, isNullable: Bool,
                                  isGenerated: Bool, noBackslashEscapes: Bool) -> String? {
        guard !isGenerated else { return nil }
        var text: String?
        if let value {
            if isExpression {
                text = isTimestampFunction(value) ? value : MySQLCatalogText.parenthesized(value)
            } else {
                text = literal(value, category: category, noBackslashEscapes: noBackslashEscapes)
            }
        }
        guard let onUpdate else { return text }
        if let text { return text + " ON UPDATE " + onUpdate }
        return isNullable ? "NULL ON UPDATE " + onUpdate : "ON UPDATE " + onUpdate
    }

    /// A literal default written for its column’s type: numbers bare, BIT and hexadecimal binary values as MySQL wrote
    /// them, everything else quoted.
    static func literal(_ value: String, category: RelationalValueCategory, noBackslashEscapes: Bool) -> String {
        switch category {
        case .bitString where value.lowercased().hasPrefix("b'"):
            return value
        case .binary where value.lowercased().hasPrefix("0x") && value.dropFirst(2).unicodeScalars.allSatisfy(\.properties.isASCIIHexDigit) && value.count > 2:
            return value
        case .integer, .decimal, .floatingPoint:
            if isNumber(value) { return value }
        default:
            break
        }
        return MySQLCatalogText.scriptLiteral(value, noBackslashEscapes: noBackslashEscapes)
    }

    /// A default whole, from the bytes `SHOW CREATE TABLE` writes in hexadecimal in the column’s character set, when they
    /// read as the text `information_schema` gives, a “?” for each character past U+FFFF; nil when they don’t, or the
    /// character set isn’t a Unicode one.
    static func wholeDefault(_ value: String, bytes: [UInt8], characterSet: String?) -> String? {
        let encoding: String.Encoding
        switch (characterSet ?? "utf8mb4").lowercased() {
        case "utf8mb4", "utf8mb3", "utf8": encoding = .utf8
        case "utf16": encoding = .utf16BigEndian
        case "utf16le": encoding = .utf16LittleEndian
        case "utf32": encoding = .utf32BigEndian
        default: return nil
        }
        guard let whole = String(bytes: bytes, encoding: encoding) else { return nil }
        let shown = String(String.UnicodeScalarView(whole.unicodeScalars.map { $0.value > 0xFFFF ? "?" : $0 }))
        return MySQLQuoting.isSameText(shown, value) ? whole : nil
    }

    /// Whether text is a plain number MySQL reads as one: `-12`, `0.50`, `1e3`.
    static func isNumber(_ text: String) -> Bool {
        guard !text.isEmpty, text.allSatisfy({ $0.isASCII && ($0.isNumber || "+-.eE".contains($0)) }) else { return false }
        return Double(text) != nil
    }

    /// The single-column foreign keys among a table’s, by column (its name’s UTF-8, as MySQL tells canonically
    /// equivalent names apart): where each column points.
    static func references(_ foreignKeys: [RelationalConstraint]) -> [[UInt8]: RelationalForeignKeyTarget] {
        var targets: [[UInt8]: RelationalForeignKeyTarget] = [:]
        for key in foreignKeys where key.columns.count == 1 {
            guard let target = key.foreignKey, targets[Array(key.columns[0].utf8)] == nil else { continue }
            targets[Array(key.columns[0].utf8)] = target
        }
        return targets
    }

    /// Where a column points, among `references(_:)`’s.
    static func reference(of column: String, in targets: [[UInt8]: RelationalForeignKeyTarget]) -> RelationalForeignKeyTarget? {
        targets[Array(column.utf8)]
    }
}

/// Indexes, keys and constraints read from `information_schema.STATISTICS`, `KEY_COLUMN_USAGE`,
/// `REFERENTIAL_CONSTRAINTS` and `CHECK_CONSTRAINTS`.
enum MySQLCatalogKeys {
    /// The indexes of a table from its rows of `MySQLCatalogSQL.indexes`, PRIMARY first, each with its facts. With `shown`,
    /// each index’s parts as `SHOW CREATE TABLE` writes them (`MySQLCreateStatement.indexParts`), an expression part that
    /// lost characters is marked where it did (`MySQLCatalogText.expression`).
    static func indexes(_ rows: [MySQLCatalogRow], table: RelationalObjectRef, isInnoDB: Bool, shown: [[UInt8]: [String]] = [:],
                        server: MySQLServerInfo? = nil) -> [(index: RelationalIndex, facts: MySQLIndexFacts)] {
        // Grouped by the names’ UTF-8: MySQL keeps canonically equivalent names apart, as Swift’s strings don’t.
        var order: [String] = []
        var grouped: [[UInt8]: [MySQLCatalogRow]] = [:]
        for row in rows {
            guard let name = row.optional("index_name") else { continue }
            if grouped[Array(name.utf8)] == nil { order.append(name) }
            grouped[Array(name.utf8), default: []].append(row)
        }
        order = order.filter { $0 == "PRIMARY" } + order.filter { $0 != "PRIMARY" }
        return order.map { name in
            let parts = (grouped[Array(name.utf8)] ?? []).sorted { ($0.int("seq") ?? 0) < ($1.int("seq") ?? 0) }
            let first = parts.first
            let type = (first?.optional("index_type") ?? "BTREE").uppercased()
            let isUnique = !(first?.bool("non_unique") ?? true)
            let isSpatial = type == "SPATIAL"
            let shownParts = shown[Array(name.utf8)] ?? []
            let factParts = parts.enumerated().map { position, row in
                MySQLIndexFacts.Part(column: row.optional("column_name"),
                                     expression: row.optional("expression").map(MySQLCatalogText.unescapedExpression).map { expression in
                                         guard shownParts.indices.contains(position) else { return expression }
                                         let part = shownParts[position]
                                         return MySQLCatalogText.expression(expression, shown: MySQLCreateStatement.group(in: part, from: part.startIndex))
                                     },
                                     // A spatial index’s parts report an internal length that isn’t a prefix.
                                     prefixLength: isSpatial ? nil : row.int("sub_part"), isDescending: row.optional("collation") == "D",
                                     cardinality: row.int64("cardinality"))
            }
            let facts = MySQLIndexFacts(name: name, type: type, isUnique: isUnique, isVisible: first.map { $0.optional("is_visible") != "NO" } ?? true,
                                        parts: factParts, comment: first?.optional("comment", emptyIsNil: true))
            let index = RelationalIndex(name: name, keys: factParts.map(key), method: type, isUnique: isUnique, isPrimary: name == "PRIMARY",
                                        isClustered: name == "PRIMARY" && isInnoDB, definition: definition(facts, table: table, server: server),
                                        comment: facts.comment, constraint: isUnique ? name : nil)
            return (index, facts)
        }
    }

    /// An index part as the shared index carries it: a column, a prefix written as MySQL writes it (`` `body`(100) ``),
    /// or an expression.
    static func key(_ part: MySQLIndexFacts.Part) -> RelationalIndexKey {
        if let expression = part.expression { return RelationalIndexKey(column: expression, isDescending: part.isDescending, isExpression: true) }
        let column = part.column ?? ""
        if let prefix = part.prefixLength {
            return RelationalIndexKey(column: MySQLCatalogText.quote(column) + "(\(prefix))", isDescending: part.isDescending, isExpression: true)
        }
        return RelationalIndexKey(column: column, isDescending: part.isDescending)
    }

    /// An index part as an index definition writes it: `` `name`(10) DESC ``, `((lower(`email`)))`.
    static func partSQL(_ part: MySQLIndexFacts.Part) -> String {
        var text: String
        if let expression = part.expression {
            text = "(" + expression + ")"
        } else {
            text = MySQLCatalogText.quote(part.column ?? "")
            if let prefix = part.prefixLength { text += "(\(prefix))" }
        }
        if part.isDescending { text += " DESC" }
        return text
    }

    /// The statement that makes an index as it is: `ALTER TABLE … ADD PRIMARY KEY (…)` for the primary key,
    /// `CREATE [UNIQUE|FULLTEXT|SPATIAL] INDEX … ON … (…)` for the rest, with its comment and visibility. On MariaDB, a
    /// vector index is `CREATE VECTOR INDEX`, and one the optimizer doesn’t use is IGNORED.
    static func definition(_ facts: MySQLIndexFacts, table: RelationalObjectRef, server: MySQLServerInfo? = nil) -> String {
        let parts = facts.parts.map(partSQL).joined(separator: ", ")
        if facts.isPrimary { return "ALTER TABLE \(MySQLCatalogText.qualified(table)) ADD PRIMARY KEY (\(parts))" }
        let isMariaDB = isMariaDBServer(server)
        var text = "CREATE "
        if isMariaDB, facts.type.caseInsensitiveCompare("VECTOR") == .orderedSame {
            text += "VECTOR "
        } else if facts.isFullText {
            text += "FULLTEXT "
        } else if facts.isSpatial {
            text += "SPATIAL "
        } else if facts.isUnique {
            text += "UNIQUE "
        }
        text += "INDEX \(MySQLCatalogText.quote(facts.name)) ON \(MySQLCatalogText.qualified(table)) (\(parts))"
        if facts.type == "HASH" { text += " USING HASH" }
        if let comment = facts.comment { text += " COMMENT " + MySQLCatalogText.scriptLiteral(comment) }
        if !facts.isVisible { text += isMariaDB ? " IGNORED" : " INVISIBLE" }
        return text
    }

    /// The primary key and unique keys among the indexes, as constraints. A unique index with an expression part stays
    /// an index only, since its columns don’t identify rows.
    static func keyConstraints(_ indexes: [(index: RelationalIndex, facts: MySQLIndexFacts)]) -> [RelationalConstraint] {
        indexes.compactMap { index, facts in
            guard facts.isUnique, !facts.parts.isEmpty, facts.parts.allSatisfy({ $0.expression == nil && $0.column != nil }) else { return nil }
            let columns = facts.parts.compactMap(\.column)
            let list = facts.parts.map(partSQL).joined(separator: ", ")
            if facts.isPrimary {
                return RelationalConstraint(name: "PRIMARY", kind: .primaryKey, columns: columns, definition: "PRIMARY KEY (\(list))", index: "PRIMARY")
            }
            return RelationalConstraint(name: facts.name, kind: .unique, columns: columns,
                                        definition: "UNIQUE KEY \(MySQLCatalogText.quote(facts.name)) (\(list))", index: facts.name, comment: facts.comment)
        }
    }

    /// A table’s foreign keys from its rows of `MySQLCatalogSQL.foreignKeys`.
    static func foreignKeys(_ rows: [MySQLCatalogRow], table: RelationalObjectRef) -> [RelationalConstraint] {
        var order: [String] = []
        var grouped: [[UInt8]: [MySQLCatalogRow]] = [:]
        for row in rows {
            guard let name = row.optional("name") else { continue }
            if grouped[Array(name.utf8)] == nil { order.append(name) }
            grouped[Array(name.utf8), default: []].append(row)
        }
        return order.compactMap { name in
            let parts = (grouped[Array(name.utf8)] ?? []).sorted { ($0.int("position") ?? 0) < ($1.int("position") ?? 0) }
            guard let first = parts.first, let referenced = first.optional("referenced_table") else { return nil }
            let target = RelationalObjectRef(database: first.optional("referenced_schema") ?? table.database, schema: "", name: referenced)
            let columns = parts.compactMap { $0.optional("column_name") }
            let referencedColumns = parts.compactMap { $0.optional("referenced_column") }
            let onUpdate = action(first.optional("update_rule"))
            let onDelete = action(first.optional("delete_rule"))
            var definition = "FOREIGN KEY (" + columns.map(MySQLCatalogText.quote).joined(separator: ", ") + ") REFERENCES "
            definition += (target.database.caseInsensitiveCompare(table.database) == .orderedSame ? MySQLCatalogText.quote(target.name)
                           : MySQLCatalogText.qualified(target))
            definition += " (" + referencedColumns.map(MySQLCatalogText.quote).joined(separator: ", ") + ")"
            if let onDelete, onDelete != .noAction, onDelete != .restrict { definition += " ON DELETE " + onDelete.rawValue }
            if let onUpdate, onUpdate != .noAction, onUpdate != .restrict { definition += " ON UPDATE " + onUpdate.rawValue }
            return RelationalConstraint(name: name, kind: .foreignKey, columns: columns, definition: definition,
                                        foreignKey: RelationalForeignKeyTarget(table: target, columns: referencedColumns), onUpdate: onUpdate, onDelete: onDelete,
                                        index: name)
        }
    }

    /// A foreign key action from `UPDATE_RULE` or `DELETE_RULE`.
    static func action(_ rule: String?) -> RelationalConstraint.Action? {
        guard let rule else { return nil }
        return RelationalConstraint.Action(rawValue: rule.uppercased())
    }

    /// The foreign keys in other tables that point at a table, from its rows of `MySQLCatalogSQL.referencingKeys`.
    static func references(_ rows: [MySQLCatalogRow]) -> [RelationalConstraintReference] {
        var order: [[UInt8]] = []
        var grouped: [[UInt8]: [MySQLCatalogRow]] = [:]
        for row in rows {
            guard let schema = row.optional("table_schema"), let table = row.optional("table_name"), let name = row.optional("name") else { continue }
            let key = Array((schema + "\u{0}" + table + "\u{0}" + name).utf8)
            if grouped[key] == nil { order.append(key) }
            grouped[key, default: []].append(row)
        }
        return order.compactMap { key in
            let parts = (grouped[key] ?? []).sorted { ($0.int("position") ?? 0) < ($1.int("position") ?? 0) }
            guard let first = parts.first, let schema = first.optional("table_schema"), let table = first.optional("table_name"),
                  let name = first.optional("name") else { return nil }
            return RelationalConstraintReference(table: RelationalObjectRef(database: schema, schema: "", name: table), constraint: name,
                                                 columns: parts.compactMap { $0.optional("column_name") },
                                                 referencedColumns: parts.compactMap { $0.optional("referenced_column") })
        }
    }

    /// A table’s CHECK constraints from its rows of `MySQLCatalogSQL.checks`: enforced ones enabled and trusted, NOT
    /// ENFORCED ones neither. With `shown`, their conditions as `SHOW CREATE TABLE` writes them
    /// (`MySQLCreateStatement.checkConditions`), one that lost characters is marked where it did.
    static func checks(_ rows: [MySQLCatalogRow], shown: [[UInt8]: String] = [:]) -> [RelationalConstraint] {
        rows.compactMap { row in
            guard let name = row.optional("name") else { return nil }
            let clause = MySQLCatalogText.expression(MySQLCatalogText.unescapedExpression(row.optional("check_clause") ?? ""), shown: shown[Array(name.utf8)])
            let enforced = row.optional("enforced").map { $0.uppercased() != "NO" } ?? true
            // MariaDB’s level: one written on a column is named after it.
            let columns = row.optional("level")?.caseInsensitiveCompare("Column") == .orderedSame ? [name] : []
            return RelationalConstraint(name: name, kind: .check, columns: columns, definition: clause, isEnabled: enforced, isTrusted: enforced)
        }
    }

    /// A table’s triggers from its rows of `MySQLCatalogSQL.triggers`.
    static func triggers(_ rows: [MySQLCatalogRow], database: String) -> [MySQLTriggerInfo] {
        rows.compactMap { row in
            guard let name = row.optional("name"), let table = row.optional("table_name") else { return nil }
            return MySQLTriggerInfo(database: database, name: name, table: table, timing: row.optional("timing") ?? "", event: row.optional("event") ?? "",
                                    order: row.int("action_order") ?? 1, body: row.optional("body") ?? "", definer: row.optional("definer") ?? "",
                                    sqlMode: row.optional("sql_mode") ?? "", created: row.optional("created"))
        }
    }

    /// A trigger as the shared details carry it, with the statement that makes it.
    static func relationalTrigger(_ trigger: MySQLTriggerInfo) -> RelationalTrigger {
        let definition = "CREATE TRIGGER \(MySQLCatalogText.quote(trigger.name)) \(trigger.timing) \(trigger.event) ON \(MySQLCatalogText.quote(trigger.table)) "
            + "FOR EACH ROW " + trigger.body
        return RelationalTrigger(name: trigger.name, timing: trigger.timing, events: [trigger.event], definition: definition)
    }
}
