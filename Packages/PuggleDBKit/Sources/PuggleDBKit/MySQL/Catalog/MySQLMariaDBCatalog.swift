import Foundation

// MARK: MariaDB’s versions

extension MySQLServerInfo {
    /// Whether the server is MariaDB at least this version, by MariaDB’s own numbers (10.11, 11.7); never MySQL or Aurora,
    /// whose numbers mean other things.
    func isMariaDB(from major: Int, _ minor: Int, _ patch: Int = 0) -> Bool {
        isMariaDB && version >= MySQLVersion(major: major, minor: minor, patch: patch)
    }

    /// VECTOR columns, vector indexes and the `VEC_…` functions (MariaDB 11.7).
    var mariaDBHasVectors: Bool { isMariaDB(from: 11, 7) }

    /// A sequence’s integer type (`CREATE SEQUENCE … AS INT UNSIGNED`, MariaDB 11.5); BIGINT before.
    var mariaDBHasSequenceTypes: Bool { isMariaDB(from: 11, 5) }

    /// CHECK constraints are enforced: MySQL from 8.0.16, MariaDB always (from 10.2).
    var enforcesChecks: Bool { isMariaDB || supportsCheckConstraints }
}

/// Whether a server is MariaDB, for code that has it optionally (nil before connecting: MySQL).
func isMariaDBServer(_ server: MySQLServerInfo?) -> Bool {
    server?.isMariaDB == true
}

/// The server’s name in sentences: MariaDB’s on MariaDB, else “MySQL”, as Aurora’s sentences have always said.
func mySQLOrMariaDB(_ server: MySQLServerInfo?) -> String {
    mySQLOrMariaDB(isMariaDB: isMariaDBServer(server))
}

func mySQLOrMariaDB(isMariaDB: Bool) -> String {
    isMariaDB ? MySQLFlavor.mariaDB.displayName : "MySQL"
}

// MARK: Table types

/// What `information_schema.TABLES.TABLE_TYPE` says an object is. MySQL writes BASE TABLE, VIEW and SYSTEM VIEW; MariaDB
/// adds SYSTEM VERSIONED (a table that keeps every version of its rows) and SEQUENCE.
enum MySQLTableType {
    /// The kind of object: a table (a system-versioned one too), a sequence or a view.
    static func kind(_ tableType: String?) -> RelationalObjectKind {
        switch (tableType ?? "BASE TABLE").uppercased() {
        case "BASE TABLE", "SYSTEM VERSIONED": .table
        case "SEQUENCE": .sequence
        default: .view
        }
    }

    /// Whether it’s MariaDB’s system-versioned table.
    static func isSystemVersioned(_ tableType: String?) -> Bool {
        tableType?.uppercased() == "SYSTEM VERSIONED"
    }

    /// The table types that hold rows on the server: BASE TABLE, and on MariaDB SYSTEM VERSIONED too.
    static func tables(server: MySQLServerInfo?) -> [String] {
        isMariaDBServer(server) ? ["BASE TABLE", "SYSTEM VERSIONED"] : ["BASE TABLE"]
    }
}

// MARK: Defaults

/// A MariaDB column default as `information_schema.COLUMNS.COLUMN_DEFAULT` and `SHOW CREATE TABLE` write it: as SQL, a
/// literal quoted with backslash escapes (`'it\'s'`), a number or bit value bare, NULL as the word (for a column whose
/// default is NULL), and an expression as it is (`current_timestamp()`, ``nextval(`shop`.`ids`)``).
struct MariaDBDefault: Hashable, Sendable {
    /// The literal’s value without its quotes, or the expression; nil without a default, or for NULL.
    var value: String?
    /// The default is an expression rather than a literal.
    var isExpression: Bool

    init(_ text: String?) {
        guard let text = text?.trimmingCharacters(in: .whitespaces), !text.isEmpty, text.uppercased() != "NULL" else {
            value = nil
            isExpression = false
            return
        }
        if text.unicodeScalars.first == "'", MySQLCreateStatement.quotedEnd(text, from: text.startIndex) == text.endIndex {
            value = Self.unquoted(text)
            isExpression = false
        } else {
            let lower = text.lowercased()
            let isBits = (lower.hasPrefix("b'") || lower.hasPrefix("x'")) && lower.hasSuffix("'")
            value = text
            isExpression = !(MySQLCatalogColumns.isNumber(text) || isBits)
        }
    }

    /// A quoted literal’s value: quotes taken off, doubled quotes made one and backslash escapes read, as MariaDB writes
    /// them.
    static func unquoted(_ literal: String) -> String {
        var scalars = Array(literal.unicodeScalars)
        guard let quote = scalars.first else { return "" }
        scalars.removeFirst()
        if scalars.last == quote { scalars.removeLast() }
        var value = String.UnicodeScalarView()
        var index = 0
        while index < scalars.count {
            let scalar = scalars[index]
            if scalar == quote, index + 1 < scalars.count, scalars[index + 1] == quote {
                value.append(quote)
                index += 2
            } else if scalar == "\\", index + 1 < scalars.count {
                switch scalars[index + 1] {
                case "0": value.append("\u{0}")
                case "n": value.append("\n")
                case "r": value.append("\r")
                case "t": value.append("\t")
                case "b": value.append("\u{8}")
                case "Z": value.append("\u{1A}")
                default: value.append(scalars[index + 1])
                }
                index += 2
            } else {
                value.append(scalar)
                index += 1
            }
        }
        return String(value)
    }

    /// The quoted literal after DEFAULT in a column’s line of `SHOW CREATE TABLE`, unquoted; nil when the default isn’t
    /// one.
    static func quotedDefault(in line: String) -> String? {
        guard let range = MySQLCreateStatement.range(of: " DEFAULT ", outsideQuotesIn: line), range.upperBound < line.endIndex,
              line.unicodeScalars[range.upperBound] == "'",
              let end = MySQLCreateStatement.quotedEnd(line, from: range.upperBound) else { return nil }
        return unquoted(String(line.unicodeScalars[range.upperBound..<end]))
    }
}

// MARK: Sequences and system versioning

/// A MariaDB sequence as it is now: its settings, and the next value no session holds in its cache, which is where the
/// sequence starts again after the server restarts (and what a dump sets it to). Numbers are kept as the server writes
/// them, since an unsigned sequence goes past what a signed 64-bit integer holds.
public struct MySQLSequenceInfo: Hashable, Sendable, Codable {
    /// Its integer type: "bigint", or what `AS` gave it (MariaDB 11.5): "int unsigned".
    public var dataType: String
    public var start: String
    public var minimum: String
    public var maximum: String
    public var increment: String
    /// How many values each server process takes at a time; 0 for none (NOCACHE).
    public var cache: String
    /// It starts again at its minimum (or maximum, going down) after its last value.
    public var cycles: Bool
    /// How many times it started again.
    public var cycleCount: String
    /// The next value no session has cached (`next_not_cached_value`).
    public var nextNotCached: String

    public init(dataType: String = "bigint", start: String = "1", minimum: String = "1", maximum: String = "9223372036854775806", increment: String = "1",
                cache: String = "1000", cycles: Bool = false, cycleCount: String = "0", nextNotCached: String = "1") {
        self.dataType = dataType
        self.start = start
        self.minimum = minimum
        self.maximum = maximum
        self.increment = increment
        self.cache = cache
        self.cycles = cycles
        self.cycleCount = cycleCount
        self.nextNotCached = nextNotCached
    }

    /// The sequence from the row its own table holds (`SELECT … FROM sequence`) and its `SHOW CREATE SEQUENCE` text (for its
    /// type); nil when the row isn’t a sequence’s.
    init?(row: MySQLCatalogRow, createStatement: String?) {
        guard let next = row.optional("next_not_cached_value") else { return nil }
        self.init(dataType: createStatement.flatMap(Self.dataType(inCreateStatement:)) ?? "bigint", start: row.optional("start_value") ?? "",
                  minimum: row.optional("minimum_value") ?? "", maximum: row.optional("maximum_value") ?? "", increment: row.optional("increment") ?? "",
                  cache: row.optional("cache_size") ?? "", cycles: row.bool("cycle_option"), cycleCount: row.optional("cycle_count") ?? "0",
                  nextNotCached: next)
    }

    /// The type `SHOW CREATE SEQUENCE` names after `as` ("int unsigned" in “CREATE SEQUENCE `s` as int unsigned start with
    /// 1 …”); nil when it names none.
    static func dataType(inCreateStatement text: String) -> String? {
        guard let word = MySQLCreateStatement.objectWordRange(in: text) else { return nil }
        let rest = String(text.unicodeScalars[word.upperBound...]).trimmingCharacters(in: .whitespaces)
        guard let first = rest.unicodeScalars.first, first == "`" || first == "\"" else { return nil }
        let afterName = String(rest.unicodeScalars[MySQLCreateStatement.skipQuoted(rest, from: rest.startIndex)...]).trimmingCharacters(in: .whitespaces)
        guard afterName.lowercased().hasPrefix("as ") else { return nil }
        let type = String(afterName.dropFirst(3))
        let end = MySQLCreateStatement.range(of: " start ", outsideQuotesIn: type)?.lowerBound ?? type.endIndex
        let name = String(type[..<end]).trimmingCharacters(in: .whitespaces).lowercased()
        return name.isEmpty ? nil : name
    }

    /// What the details list about it, by title.
    var properties: [String: String] {
        var properties = ["Type": dataType, "Start": start, "Minimum": minimum, "Maximum": maximum, "Increment": increment,
                          "Cycles": cycles ? "Yes" : "No", "Next value (not cached)": nextNotCached]
        properties["Cache"] = cache == "0" ? "None" : cache
        if cycles { properties["Times cycled"] = cycleCount }
        return properties
    }
}

/// How a MariaDB system-versioned table keeps its history: in the same table, each row version stamped with when it
/// began and ended, in two columns its `PERIOD FOR SYSTEM_TIME` names (or MariaDB’s hidden ROW_START and ROW_END).
/// Queries see the current rows unless they ask `FOR SYSTEM_TIME`.
public struct MySQLSystemVersioning: Hashable, Sendable, Codable {
    /// The column that holds when a row version began: "valid_from", or "ROW_START" when MariaDB made it.
    public var startColumn: String
    /// The column that holds when a row version ended; the current one ends at TIMESTAMP’s largest value.
    public var endColumn: String
    /// The table names the columns itself (`GENERATED ALWAYS AS ROW START`), rather than having MariaDB’s hidden ones.
    public var hasOwnColumns: Bool

    public init(startColumn: String = "ROW_START", endColumn: String = "ROW_END", hasOwnColumns: Bool = false) {
        self.startColumn = startColumn
        self.endColumn = endColumn
        self.hasOwnColumns = hasOwnColumns
    }

    /// The table’s versioning from its columns’ facts: its own period columns, else MariaDB’s hidden ones.
    init(columns: [MySQLColumnFacts]) {
        let start = columns.first { $0.systemTime == .rowStart }
        let end = columns.first { $0.systemTime == .rowEnd }
        if let start, let end {
            self.init(startColumn: start.name, endColumn: end.name, hasOwnColumns: true)
        } else {
            self.init()
        }
    }

    /// What the details list about it, by title.
    var properties: [String: String] {
        ["System versioning": "Every version of each row is kept, from " + startColumn + " to " + endColumn]
    }
}

// MARK: MariaDB’s catalog queries

/// The catalog queries MariaDB answers differently: its `information_schema` has no SRS_ID, IS_VISIBLE, ENFORCED or
/// VIEW_TABLE_USAGE, keeps CHECK constraints per table (with their LEVEL), writes a JSON column as LONGTEXT checked by
/// `json_valid`, and reads a spatial column’s SRID from `GEOMETRY_COLUMNS`.
enum MariaDBCatalogSQL {
    typealias Text = MySQLCatalogText

    /// The base names of the spatial types, as `DATA_TYPE` writes them.
    static let spatialTypes = ["geometry", "point", "linestring", "polygon", "multipoint", "multilinestring", "multipolygon", "geometrycollection"]

    /// The condition that a CHECK constraint is the one MariaDB gives a JSON column: on the column, named after it,
    /// `json_valid(`column`)`.
    static func isJSONCheck(name: String, level: String, clause: String) -> String {
        "\(level) = 'Column' AND \(clause) = CONCAT('json_valid(`', REPLACE(\(name), '`', '``'), '`)')"
    }

    /// Columns in order, as `MySQLCatalogSQL.columns` reads them, with `srs_id` from `GEOMETRY_COLUMNS` (0, no SRID, as
    /// NULL) and `is_json` for a LONGTEXT column MariaDB checks with `json_valid` (what `JSON` makes).
    static func columns(in database: String, table: String? = nil) -> String {
        let schema = Text.literal(database)
        var filter = "c.TABLE_SCHEMA = \(schema)"
        var checkFilter = "k.CONSTRAINT_SCHEMA = \(schema)"
        var geometryFilter = "g.G_TABLE_SCHEMA = \(schema)"
        if let table {
            let name = Text.literal(table)
            filter += " AND c.TABLE_NAME = \(name)"
            checkFilter += " AND k.TABLE_NAME = \(name)"
            geometryFilter += " AND g.G_TABLE_NAME = \(name)"
        }
        return """
            SELECT c.TABLE_NAME AS table_name, c.COLUMN_NAME AS name, c.ORDINAL_POSITION AS position, c.COLUMN_DEFAULT AS column_default,
                   c.IS_NULLABLE AS is_nullable, c.DATA_TYPE AS data_type, c.COLUMN_TYPE AS column_type, c.COLUMN_KEY AS column_key, c.EXTRA AS extra,
                   c.CHARACTER_SET_NAME AS character_set, c.COLLATION_NAME AS collation, c.COLUMN_COMMENT AS comment,
                   c.GENERATION_EXPRESSION AS generation_expression, NULLIF(g.SRID, 0) AS srs_id, k.CONSTRAINT_NAME IS NOT NULL AS is_json
            FROM information_schema.COLUMNS AS c
            LEFT JOIN information_schema.CHECK_CONSTRAINTS AS k
              ON \(checkFilter) AND k.CONSTRAINT_SCHEMA = c.TABLE_SCHEMA AND k.TABLE_NAME = c.TABLE_NAME AND k.CONSTRAINT_NAME = c.COLUMN_NAME
             AND c.DATA_TYPE = 'longtext' AND \(isJSONCheck(name: "c.COLUMN_NAME", level: "k.LEVEL", clause: "k.CHECK_CLAUSE"))
            LEFT JOIN information_schema.GEOMETRY_COLUMNS AS g
              ON \(geometryFilter) AND g.G_TABLE_SCHEMA = c.TABLE_SCHEMA AND g.G_TABLE_NAME = c.TABLE_NAME AND g.G_GEOMETRY_COLUMN = c.COLUMN_NAME
             AND c.DATA_TYPE IN (\(spatialTypes.map(Text.literal).joined(separator: ", ")))
            WHERE \(filter) ORDER BY c.TABLE_NAME, c.ORDINAL_POSITION
            """
    }

    /// One table’s index parts, PRIMARY first: an IGNORED index (MariaDB’s word for one the optimizer doesn’t use) is
    /// one that isn’t visible; MariaDB has no index parts on expressions.
    static func indexes(_ ref: RelationalObjectRef) -> String {
        """
        SELECT INDEX_NAME AS index_name, NON_UNIQUE AS non_unique, SEQ_IN_INDEX AS seq, COLUMN_NAME AS column_name, COLLATION AS collation,
               SUB_PART AS sub_part, INDEX_TYPE AS index_type, IF(IGNORED = 'YES', 'NO', 'YES') AS is_visible, NULL AS expression,
               INDEX_COMMENT AS comment, CARDINALITY AS cardinality
        FROM information_schema.STATISTICS WHERE TABLE_SCHEMA = \(Text.literal(ref.database)) AND TABLE_NAME = \(Text.literal(ref.name))
        ORDER BY INDEX_NAME = 'PRIMARY' DESC, INDEX_NAME, SEQ_IN_INDEX
        """
    }

    /// One table’s CHECK constraints, always enforced, with their LEVEL ("Column" for one written on a column, named
    /// after it). The check MariaDB gives a JSON column is left out: it’s the column’s type.
    static func checks(_ ref: RelationalObjectRef) -> String {
        """
        SELECT CONSTRAINT_NAME AS name, 'YES' AS enforced, CHECK_CLAUSE AS check_clause, LEVEL AS level
        FROM information_schema.CHECK_CONSTRAINTS
        WHERE CONSTRAINT_SCHEMA = \(Text.literal(ref.database)) AND TABLE_NAME = \(Text.literal(ref.name))
          AND NOT (\(isJSONCheck(name: "CONSTRAINT_NAME", level: "LEVEL", clause: "CHECK_CLAUSE")))
        ORDER BY CONSTRAINT_NAME
        """
    }

    /// A sequence’s settings and next uncached value, from the one row its own table holds.
    static func sequence(_ ref: RelationalObjectRef) -> String {
        """
        SELECT next_not_cached_value, minimum_value, maximum_value, start_value, increment, cache_size, cycle_option, cycle_count
        FROM \(Text.qualified(ref))
        """
    }

    /// Every account, as `MySQLCatalogSQL.accounts` reads them: MariaDB keeps whether an account is locked in
    /// `mysql.global_priv` and marks a role in `mysql.user` (`is_role`).
    static let accounts = """
        SELECT u.User AS user, u.Host AS host,
               IF(JSON_VALUE(p.Priv, '$.account_locked') = 'true', 'Y', 'N') AS account_locked, u.password_expired AS password_expired,
               u.plugin AS plugin, u.authentication_string = '' AS empty_password, u.is_role = 'Y' AS is_granted
        FROM mysql.user AS u LEFT JOIN mysql.global_priv AS p ON p.User = u.User AND p.Host = u.Host ORDER BY u.User, u.Host
        """

    /// The views a database’s views use, as `MySQLCatalogSQL.viewTableUsage` lists them: MariaDB doesn’t track them, so
    /// they’re found in each view’s definition (`VIEW_DEFINITION`), where MariaDB names every table and view it uses as
    /// `` `database`.`name` ``.
    static func views(in database: String, view: String? = nil) -> String {
        var filter = "TABLE_SCHEMA = \(Text.literal(database))"
        if let view { filter += " AND TABLE_NAME = \(Text.literal(view))" }
        return "SELECT TABLE_SCHEMA AS view_schema, TABLE_NAME AS view_name, VIEW_DEFINITION AS definition FROM information_schema.VIEWS WHERE \(filter)"
    }

    /// The views of the databases with their definitions, as `views(in:view:)` lists them.
    static func views(inAny databases: [String]) -> String {
        let list = databases.map(Text.literal).joined(separator: ", ")
        return "SELECT TABLE_SCHEMA AS view_schema, TABLE_NAME AS view_name, VIEW_DEFINITION AS definition FROM information_schema.VIEWS "
            + "WHERE TABLE_SCHEMA IN (\(list.isEmpty ? "NULL" : list))"
    }

    /// The views anywhere whose definitions may name `` `database`.`name` `` (a table, view or function), as
    /// `views(in:view:)` lists them; `uses(_:named:)` tells which do.
    static func views(naming database: String, _ name: String) -> String {
        "SELECT TABLE_SCHEMA AS view_schema, TABLE_NAME AS view_name, VIEW_DEFINITION AS definition FROM information_schema.VIEWS "
            + "WHERE LOCATE(\(Text.literal(Text.quote(database) + "." + Text.quote(name))), VIEW_DEFINITION) > 0"
    }

    /// Whether a view’s definition names `` `database`.`name` ``, scalar by scalar.
    static func uses(_ definition: String, named database: String, _ name: String) -> Bool {
        qualifiedNames(in: definition).contains { ScalarName.same($0.database, database) && ScalarName.same($0.name, name) }
    }

    /// The stored functions among names a view’s definition gives (`qualifiedNames`).
    static func functions(among names: [(database: String, name: String)]) -> String {
        let matches = names.map { "(ROUTINE_SCHEMA = \(Text.literal($0.database)) AND ROUTINE_NAME = \(Text.literal($0.name)))" }
        return "SELECT ROUTINE_SCHEMA AS routine_schema, ROUTINE_NAME AS routine_name FROM information_schema.ROUTINES "
            + "WHERE ROUTINE_TYPE = 'FUNCTION' AND (\(matches.isEmpty ? "FALSE" : matches.joined(separator: " OR ")))"
    }

    /// The objects a view’s definition names as `` `database`.`name` `` (MariaDB writes every table, view and function
    /// that way), in order, each once.
    static func qualifiedNames(in definition: String) -> [(database: String, name: String)] {
        var names: [(database: String, name: String)] = []
        let scalars = definition.unicodeScalars
        var index = scalars.startIndex
        while index < scalars.endIndex {
            let scalar = scalars[index]
            if scalar == "'" || scalar == "\"" {
                index = MySQLCreateStatement.skipQuoted(definition, from: index)
                continue
            }
            guard scalar == "`" else {
                index = scalars.index(after: index)
                continue
            }
            let firstEnd = MySQLCreateStatement.skipQuoted(definition, from: index)
            let database = MySQLQuoting.unquoted(String(scalars[index..<firstEnd]))
            guard firstEnd < scalars.endIndex, scalars[firstEnd] == ".", scalars.index(after: firstEnd) < scalars.endIndex,
                  scalars[scalars.index(after: firstEnd)] == "`" else {
                index = firstEnd
                continue
            }
            let secondStart = scalars.index(after: firstEnd)
            let secondEnd = MySQLCreateStatement.skipQuoted(definition, from: secondStart)
            let name = MySQLQuoting.unquoted(String(scalars[secondStart..<secondEnd]))
            // `db`.`table`.`column` names a column: its first two names are still the table.
            if !names.contains(where: { $0.database.utf8.elementsEqual(database.utf8) && $0.name.utf8.elementsEqual(name.utf8) }) {
                names.append((database, name))
            }
            index = secondEnd
            while index < scalars.endIndex, scalars[index] == "." {
                let next = scalars.index(after: index)
                guard next < scalars.endIndex, scalars[next] == "`" else { break }
                index = MySQLCreateStatement.skipQuoted(definition, from: next)
            }
        }
        return names
    }
}

// MARK: MariaDB’s DDL

/// What MariaDB writes differently in DDL: a spatial column’s SRID as `REF_SYSTEM_ID=n`, a system-versioned table’s
/// period columns as `GENERATED ALWAYS AS ROW START`, no index parts on expressions, and ALTER TABLE on a
/// system-versioned table with `system_versioning_alter_history` set to KEEP for the statement (MariaDB refuses it
/// otherwise).
enum MariaDBDDL {
    /// A column type as MariaDB writes it: "point REF_SYSTEM_ID=4326" for "point SRID 4326"; other types as they are.
    static func typeName(_ type: String) -> String {
        let trimmed = type.trimmingCharacters(in: .whitespaces)
        let (base, srid) = MySQLCatalogTypeNames.splitSRID(trimmed)
        guard let srid else { return trimmed }
        return base + " REF_SYSTEM_ID=" + srid
    }

    /// The period a computed expression stands for: "ROW START" or "ROW END"; nil for any other expression.
    static func systemTime(_ expression: String?) -> MySQLColumnFacts.SystemTime? {
        expression.flatMap { MySQLColumnFacts.SystemTime(rawValue: $0.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()) }
    }

    /// Why MariaDB can’t make an index as drafted, beyond what `MySQLDDLStatements.indexProblem` says; nil when it can (or
    /// the server isn’t MariaDB).
    static func indexProblem(_ index: RelationalIndexDraft, server: MySQLServerInfo?) -> String? {
        guard isMariaDBServer(server) else { return nil }
        if index.keys.contains(where: { $0.isExpression && !MySQLDDLStatements.isPrefixPart($0.column.trimmingCharacters(in: .whitespacesAndNewlines)) }) {
            return "MariaDB indexes can’t have parts that are expressions, so the index “\(index.name)” wasn’t made. Index a generated column instead."
        }
        if index.method.uppercased() == "VECTOR", !(server?.mariaDBHasVectors ?? false) {
            return "Vector indexes need MariaDB 11.7 or later."
        }
        return nil
    }

    /// An ALTER TABLE for a system-versioned table, run with its history kept as it is
    /// (`SET STATEMENT system_versioning_alter_history = KEEP FOR …`).
    static func keepingHistory(_ statement: String) -> String {
        "SET STATEMENT system_versioning_alter_history = KEEP FOR " + statement
    }

    /// The CHECKs written on a column, which MariaDB names after the column and keeps in its definition, by the column’s
    /// name in lower case: MODIFY and CHANGE COLUMN drop one unless it’s written again, and DROP CONSTRAINT doesn’t
    /// reach one.
    static func columnChecks(_ constraints: [RelationalConstraint], columns: [RelationalColumnInfo]) -> [String: String] {
        var checks: [String: String] = [:]
        for constraint in constraints where constraint.kind == .check && constraint.columns.count == 1
            && MySQLQuoting.isSameName(constraint.columns[0], constraint.name)
            && columns.contains(where: { MySQLQuoting.isSameName($0.name, constraint.name) }) {
            checks[constraint.name.lowercased()] = constraint.definition
        }
        return checks
    }

    /// How MariaDB drops a CHECK it keeps in a column’s definition, as the table’s structure changes write it (the column
    /// again without it); nil when `name` isn’t one, or the server isn’t MariaDB. With `unqualified`, the table is named
    /// without its database, as scripts name it.
    static func columnCheckDrop(_ name: String, details: RelationalTableDetails, server: MySQLServerInfo?, unqualified: Bool = false) -> [String]? {
        guard isMariaDBServer(server), columnChecks(details.constraints, columns: details.columns)[name.lowercased()] != nil else { return nil }
        var details = details
        if unqualified { details.object.ref.database = "" }
        return MySQLAlterPlanner.plan([.dropConstraint(name: name)], for: details, server: server).statements
    }

    /// A table’s statement with the sequences its defaults take values from named without `database` when they’re in it
    /// (`nextval(`seq`)` for SHOW CREATE TABLE’s `nextval(`db`.`seq`)`), so run in another database the table uses that
    /// database’s own sequence.
    static func sequencesUnqualified(in statement: String, database: String) -> String {
        let scalars = statement.unicodeScalars
        let qualifier = Array((MySQLCatalogText.quote(database) + ".`").unicodeScalars)
        var output = String.UnicodeScalarView()
        var index = scalars.startIndex
        var word = ""
        var callsSequence = false
        while index < scalars.endIndex {
            let scalar = scalars[index]
            if scalar == "'" || scalar == "\"" || scalar == "`" {
                if scalar == "`", callsSequence, scalars[index...].starts(with: qualifier) {
                    // Drop the database and its dot; the sequence’s name follows.
                    index = scalars.index(index, offsetBy: qualifier.count - 1)
                    callsSequence = false
                    continue
                }
                let end = MySQLCreateStatement.skipQuoted(statement, from: index)
                output.append(contentsOf: scalars[index..<end])
                index = end
                word = ""
                callsSequence = false
                continue
            }
            output.append(scalar)
            index = scalars.index(after: index)
            if scalar.properties.isAlphabetic || scalar.properties.numericType != nil || scalar == "_" || scalar == "$" {
                word.unicodeScalars.append(scalar)
                callsSequence = false
            } else if scalar == "(" {
                callsSequence = ["nextval", "lastval", "setval"].contains(word.lowercased())
                word = ""
            } else {
                word = ""
                // Spaces may come between the parenthesis and the name.
                if scalar != " " { callsSequence = false }
            }
        }
        return String(output)
    }

    /// A column’s CHECK as it follows the column’s definition in MODIFY or CHANGE COLUMN, with the column’s quoted name
    /// in the condition changed to `name` when the column is renamed.
    static func columnCheck(_ condition: String, column original: String, renamedTo name: String) -> String {
        var condition = condition
        if original != name {
            condition = condition.replacingOccurrences(of: MySQLCatalogText.quote(original), with: MySQLCatalogText.quote(name), options: .caseInsensitive)
        }
        return " CHECK " + MySQLCatalogText.parenthesized(condition)
    }
}
