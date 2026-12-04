import Foundation

/// A table’s definition as `SHOW CREATE TABLE` writes it (backtick names, one column, key or constraint per line), read
/// into its parts so a copy can make it again under another name: its foreign keys set aside to be added once every
/// table has its rows, constraint names made the copy’s own, indexes left out when the copy doesn’t take them, and the
/// AUTO_INCREMENT counter left behind when the copy numbers its own rows.
struct MySQLCreateTable: Hashable, Sendable {
    /// What a line of the definition is.
    enum Kind: Hashable, Sendable {
        case column(name: String)
        case primaryKey
        /// A UNIQUE KEY: a constraint the copy keeps.
        case uniqueKey
        /// An index the copy takes only with its indexes (KEY, FULLTEXT, SPATIAL, MariaDB’s VECTOR), and the columns it starts with.
        case index(firstColumn: String?)
        case foreignKey(MySQLForeignKeyText)
        case check(name: String)
        /// Anything else, kept as it is.
        case other
    }

    /// A line between the parentheses, without its comma.
    struct Line: Hashable, Sendable {
        var text: String
        var kind: Kind
    }

    var lines: [Line]
    /// What follows the closing parenthesis: the table options (ENGINE, CHARSET, AUTO_INCREMENT…) and any partitioning.
    var options: String

    /// Reads `SHOW CREATE TABLE`’s text; nil for text that isn’t laid out that way.
    init?(_ text: String) {
        let all = Self.lines(of: text)
        guard let header = all.first?.trimmingCharacters(in: .whitespaces), header.uppercased().hasPrefix("CREATE TABLE"), header.hasSuffix("("),
              let close = all.indices.dropFirst().first(where: { all[$0].hasPrefix(")") }) else { return nil }
        lines = all[1..<close].compactMap { raw in
            var text = raw.trimmingCharacters(in: .whitespaces)
            if text.hasSuffix(",") { text.removeLast() }
            return text.isEmpty ? nil : Line(text: text, kind: Self.kind(of: text))
        }
        options = all[close...].joined(separator: "\n").dropFirst().trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The text’s lines; a line break inside a quoted name stays in it.
    private static func lines(of text: String) -> [String] {
        let tokens = MySQLTransferTokens(text)
        var lines: [String] = []
        var start = 0
        for token in tokens.tokens where token.kind == .space {
            for index in token.start..<token.end where tokens.bytes[index] == UInt8(ascii: "\n") {
                lines.append(String(decoding: tokens.bytes[start..<index], as: UTF8.self))
                start = index + 1
            }
        }
        lines.append(String(decoding: tokens.bytes[start...], as: UTF8.self))
        return lines
    }

    private static func kind(of line: String) -> Kind {
        let tokens = MySQLTransferTokens(line)
        let significant = tokens.significant
        guard let first = significant.first else { return .other }
        let word = { (index: Int) in index < significant.count ? tokens.text(of: significant[index]).uppercased() : "" }
        if first.kind == .quoted { return .column(name: unquote(tokens.text(of: first))) }
        switch word(0) {
        case "PRIMARY": return .primaryKey
        case "UNIQUE": return .uniqueKey
        case "KEY", "INDEX", "FULLTEXT", "SPATIAL", "VECTOR":
            // The first key part: after the name (and the word KEY or INDEX), in parentheses.
            guard let open = significant.firstIndex(where: { tokens.text(of: $0) == "(" }), open + 1 < significant.count,
                  significant[open + 1].kind == .quoted else { return .index(firstColumn: nil) }
            return .index(firstColumn: unquote(tokens.text(of: significant[open + 1])))
        case "CONSTRAINT":
            let name = significant.count > 1 && significant[1].kind == .quoted ? unquote(tokens.text(of: significant[1])) : ""
            let next = word(name.isEmpty ? 1 : 2)
            if next == "CHECK" { return .check(name: name) }
            if next == "FOREIGN", let foreignKey = MySQLForeignKeyText(line) { return .foreignKey(foreignKey) }
            return .other
        default:
            return .other
        }
    }

    /// A backtick-quoted name without its backticks, doubled ones made single.
    static func unquote(_ quoted: String) -> String {
        guard quoted.utf8.count >= 2, quoted.utf8.first == UInt8(ascii: "`"), quoted.utf8.last == UInt8(ascii: "`") else { return quoted }
        return MySQLQuoting.unquoted(quoted)
    }

    /// A constraint’s line with the constraint named `name`.
    private static func renaming(_ line: String, to name: String) -> String {
        let tokens = MySQLTransferTokens(line)
        guard tokens.significant.count > 1 else { return line }
        let old = tokens.significant[1]
        return String(decoding: tokens.bytes[..<old.start], as: UTF8.self) + MySQLTransferSQL.quote(name) + String(decoding: tokens.bytes[old.end...], as: UTF8.self)
    }

    /// The foreign keys, in order.
    var foreignKeys: [MySQLForeignKeyText] {
        lines.compactMap { if case .foreignKey(let key) = $0.kind { key } else { nil } }
    }

    /// The column numbered by the server, when one is: the line that says AUTO_INCREMENT.
    var autoIncrementColumn: String? {
        for line in lines {
            guard case .column(let name) = line.kind else { continue }
            let tokens = MySQLTransferTokens(line.text)
            if tokens.words.contains(where: { tokens.text(of: $0).uppercased() == "AUTO_INCREMENT" }) { return name }
        }
        return nil
    }

    /// The CREATE TABLE for a copy: named `target`, without foreign keys, its CHECK constraints renamed for a copy
    /// under another name, without indexes unless `keepsIndexes` (one an AUTO_INCREMENT column needs stays), and
    /// without the AUTO_INCREMENT counter unless `keepsCounter`.
    func statement(for target: RelationalObjectRef, renamedFrom source: String, keepsIndexes: Bool, keepsCounter: Bool, maxNameLength: Int = 64) -> String {
        let numbered = autoIncrementColumn
        let kept = lines.compactMap { line -> String? in
            switch line.kind {
            case .foreignKey:
                return nil
            case .index(let first):
                // The AUTO_INCREMENT column's own key, named as MySQL compares column names: in any case, but scalar by scalar.
                let isCounters = first.map { first in numbered.map { MySQLQuoting.isSameName(first, $0) } ?? false } ?? false
                return keepsIndexes || isCounters ? line.text : nil
            case .check(let name) where !name.isEmpty && !ScalarName.same(source, target.name):
                return Self.renaming(line.text, to: RelationalTransferNames.renamed(name, from: source, to: target.name, maxLength: maxNameLength))
            default:
                return line.text
            }
        }
        var tableOptions = options
        if !keepsCounter, let range = tableOptions.range(of: #"\s*AUTO_INCREMENT=\d+"#, options: .regularExpression) {
            tableOptions.removeSubrange(range)
        }
        return "CREATE TABLE " + MySQLTransferSQL.qualifiedName(target) + " (\n  " + kept.joined(separator: ",\n  ") + "\n) " + tableOptions
    }
}

/// A foreign key line of `SHOW CREATE TABLE`: `CONSTRAINT `name` FOREIGN KEY (`a`) REFERENCES `t` (`id`) ON DELETE …`.
struct MySQLForeignKeyText: Hashable, Sendable {
    var name: String
    /// `(`a`, `b`)`, as written.
    var columns: String
    /// The table it points at, and its database when the line names one (another database’s).
    var referencedDatabase: String?
    var referencedTable: String
    /// `(`id`)`, as written.
    var referencedColumns: String
    /// What follows: `ON DELETE CASCADE ON UPDATE RESTRICT`, or nothing.
    var actions: String

    init?(_ line: String) {
        let tokens = MySQLTransferTokens(line)
        let significant = tokens.significant
        func text(_ index: Int) -> String { index < significant.count ? tokens.text(of: significant[index]) : "" }
        guard text(0).uppercased() == "CONSTRAINT", significant.count > 1, significant[1].kind == .quoted else { return nil }
        name = MySQLCreateTable.unquote(text(1))
        guard text(2).uppercased() == "FOREIGN", text(3).uppercased() == "KEY", text(4) == "(" else { return nil }
        guard let close = (4..<significant.count).first(where: { text($0) == ")" }) else { return nil }
        columns = String(decoding: tokens.bytes[significant[4].start..<significant[close].end], as: UTF8.self)
        var index = close + 1
        guard text(index).uppercased() == "REFERENCES", significant.count > index + 1, significant[index + 1].kind == .quoted else { return nil }
        index += 1
        if text(index + 1) == ".", significant.count > index + 2, significant[index + 2].kind == .quoted {
            referencedDatabase = MySQLCreateTable.unquote(text(index))
            referencedTable = MySQLCreateTable.unquote(text(index + 2))
            index += 3
        } else {
            referencedDatabase = nil
            referencedTable = MySQLCreateTable.unquote(text(index))
            index += 1
        }
        guard text(index) == "(", let end = (index..<significant.count).first(where: { text($0) == ")" }) else { return nil }
        referencedColumns = String(decoding: tokens.bytes[significant[index].start..<significant[end].end], as: UTF8.self)
        actions = String(decoding: tokens.bytes[significant[end].end...], as: UTF8.self).trimmingCharacters(in: .whitespaces)
    }

    /// The table it points at, in `database` when the line names none.
    func referenced(in database: String) -> RelationalObjectRef {
        RelationalObjectRef(database: referencedDatabase ?? database, schema: "", name: referencedTable)
    }

    /// `ALTER TABLE … ADD CONSTRAINT …` adding it to `table`, pointing at `referenced`, under `name`.
    func addStatement(to table: RelationalObjectRef, pointingAt referenced: RelationalObjectRef, name: String) -> String {
        "ALTER TABLE " + MySQLTransferSQL.qualifiedName(table) + " ADD CONSTRAINT " + MySQLTransferSQL.quote(name) + " FOREIGN KEY " + columns
            + " REFERENCES " + MySQLTransferSQL.qualifiedName(referenced) + " " + referencedColumns + (actions.isEmpty ? "" : " " + actions)
    }
}
