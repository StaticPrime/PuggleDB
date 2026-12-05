import Foundation

/// A CREATE TABLE statement read into its parts, each kept as written: its columns (name, type, and each constraint's
/// text), its table constraints, WITHOUT ROWID and STRICT, and the comments in it. SQLite keeps a table's CREATE
/// statement as it was written, so this is where what the PRAGMAs don't say comes from (CHECK constraints, generated
/// columns' expressions, collations, AUTOINCREMENT, constraint names, DEFERRABLE, comments), and what a rebuild writes
/// back with its changes. Comments on a column's line, or on lines of their own just above it, are the column's; one
/// on the line of the opening parenthesis is the table's.
struct SQLiteTableDefinition: Hashable, Sendable {
    /// What a column's constraint is.
    enum ColumnConstraintKind: String, Hashable, Sendable {
        case primaryKey, notNull, null, unique, check, defaultValue, collate, references, generated
    }

    /// One of a column's constraints: its kind, its name (`CONSTRAINT name`), and its text as written without the name.
    struct ColumnConstraint: Hashable, Sendable {
        var kind: ColumnConstraintKind
        var name: String?
        var text: String
    }

    struct Column: Hashable, Sendable {
        var name: String
        /// The declared type as written; empty without one.
        var type: String
        var constraints: [ColumnConstraint]
        var comment: String?

        func constraint(_ kind: ColumnConstraintKind) -> ColumnConstraint? { constraints.first { $0.kind == kind } }
    }

    enum TableConstraintKind: String, Hashable, Sendable {
        case primaryKey, unique, check, foreignKey
    }

    /// A table constraint: its kind, its name, and its text as written without the name.
    struct TableConstraint: Hashable, Sendable {
        var kind: TableConstraintKind
        var name: String?
        var text: String
        var comment: String?
    }

    var name: String
    var columns: [Column]
    var constraints: [TableConstraint]
    var withoutRowID: Bool
    var isStrict: Bool
    /// The table's comment: one on the line of the opening parenthesis.
    var comment: String?

    init(name: String, columns: [Column], constraints: [TableConstraint] = [], withoutRowID: Bool = false, isStrict: Bool = false,
         comment: String? = nil) {
        self.name = name
        self.columns = columns
        self.constraints = constraints
        self.withoutRowID = withoutRowID
        self.isStrict = isStrict
        self.comment = comment
    }

    func column(_ name: String) -> Column? { columns.first { SQLiteNames.same($0.name, name) } }

    func columnIndex(_ name: String) -> Int? { columns.firstIndex { SQLiteNames.same($0.name, name) } }

    // MARK: Reading

    /// The statement read, or nil when it isn't a CREATE TABLE with a column list (a virtual table's, or text SQLite
    /// wouldn't take).
    init?(sql: String) {
        let source = SQLiteSource(sql)
        let tokens = source.tokens
        let code = tokens.indices.filter { tokens[$0].kind != .comment }
        var position = 0
        func token(_ offset: Int = 0) -> SQLiteSource.Token? { position + offset < code.count ? tokens[code[position + offset]] : nil }
        guard source.isWord(token(), "create") else { return nil }
        position += 1
        if source.isWord(token(), "temp") || source.isWord(token(), "temporary") { position += 1 }
        guard source.isWord(token(), "table") else { return nil }
        position += 1
        if source.isWord(token(), "if"), source.isWord(token(1), "not"), source.isWord(token(2), "exists") { position += 3 }
        guard let first = token(), let firstName = source.name(first) else { return nil }
        var tableName = firstName
        position += 1
        if source.isMark(token(), "."), let second = token(1), let secondName = source.name(second) {
            tableName = secondName
            position += 2
        }
        guard source.isMark(token(), "("), let open = code.indices.contains(position) ? code[position] : nil else { return nil }
        // The column list's end.
        var depth = 0
        var close: Int?
        for index in open..<tokens.count where tokens[index].kind == .punctuation {
            let mark = source.text(of: tokens[index])
            if mark == "(" { depth += 1 } else if mark == ")" {
                depth -= 1
                if depth == 0 {
                    close = index
                    break
                }
            }
        }
        guard let close else { return nil }
        // Items between the parentheses, split at commas outside parentheses, with their comments: one on the line of
        // the item's end (or of the comma after it) is its own, one on a line of its own the next item's, and one on the
        // line of the opening parenthesis the table's.
        var items: [[Int]] = [[]]
        var comments: [[String]] = [[]]
        var tableComment: String?
        var pending: [String] = []
        var previous = open
        var previousWasComma = false
        depth = 0
        for index in (open + 1)..<close {
            let token = tokens[index]
            if token.kind == .comment {
                let text = Self.commentText(source.text(of: token))
                let sameLine = !source.units[tokens[previous].end..<token.location].contains(10)
                if sameLine, previous == open {
                    tableComment = Self.joined(tableComment, text)
                } else if sameLine, pending.isEmpty {
                    comments[max(0, items.count - (previousWasComma ? 2 : 1))].append(text)
                } else {
                    pending.append(text)
                }
                previous = index
                continue
            }
            if token.kind == .punctuation {
                let mark = source.text(of: token)
                if mark == "(" { depth += 1 } else if mark == ")" { depth -= 1 }
                if mark == ",", depth == 0 {
                    items.append([])
                    comments.append([])
                    previousWasComma = true
                    previous = index
                    continue
                }
            }
            if items[items.count - 1].isEmpty, !pending.isEmpty {
                comments[comments.count - 1] += pending
                pending = []
            }
            items[items.count - 1].append(index)
            previousWasComma = false
            previous = index
        }
        if !pending.isEmpty, let last = items.lastIndex(where: { !$0.isEmpty }) { comments[last] += pending }
        var columns: [Column] = []
        var constraints: [TableConstraint] = []
        var inConstraints = false
        for (item, itemComments) in zip(items, comments) where !item.isEmpty {
            let comment = itemComments.isEmpty ? nil : itemComments.joined(separator: "\n")
            let firstWord = source.word(tokens[item[0]])
            if inConstraints || ["constraint", "primary", "unique", "check", "foreign"].contains(firstWord ?? "") {
                inConstraints = true
                let parts = Self.tableConstraints(item, tokens: tokens, source: source)
                guard !parts.isEmpty else { return nil }
                for (offset, part) in parts.enumerated() {
                    constraints.append(TableConstraint(kind: part.kind, name: part.name, text: part.text, comment: offset == parts.count - 1 ? comment : nil))
                }
            } else {
                guard var column = Self.column(item, tokens: tokens, source: source) else { return nil }
                column.comment = comment
                columns.append(column)
            }
        }
        // Options after the column list: WITHOUT ROWID and STRICT, separated by commas.
        var withoutRowID = false
        var isStrict = false
        let after = code.filter { $0 > close }
        var index = 0
        while index < after.count {
            let token = tokens[after[index]]
            if source.isWord(token, "without"), index + 1 < after.count, source.isWord(tokens[after[index + 1]], "rowid") {
                withoutRowID = true
                index += 2
            } else if source.isWord(token, "strict") {
                isStrict = true
                index += 1
            } else if source.isMark(token, ",") || source.isMark(token, ";") {
                index += 1
            } else {
                return nil
            }
        }
        self.init(name: tableName, columns: columns, constraints: constraints, withoutRowID: withoutRowID, isStrict: isStrict, comment: tableComment)
    }

    private static func joined(_ first: String?, _ second: String) -> String {
        guard let first, !first.isEmpty else { return second }
        return first + "\n" + second
    }

    /// A comment's text: without `--`, or `/*` and `*/`, and the space around it.
    static func commentText(_ comment: String) -> String {
        var text = Substring(comment)
        if text.hasPrefix("--") {
            text = text.dropFirst(2)
        } else if text.hasPrefix("/*") {
            text = text.dropFirst(2)
            if text.hasSuffix("*/") { text = text.dropLast(2) }
        }
        return text.trimmingCharacters(in: .whitespaces)
    }

    /// A column definition: its name, its type up to the first constraint, and its constraints.
    private static func column(_ indexes: [Int], tokens: [SQLiteSource.Token], source: SQLiteSource) -> Column? {
        guard let first = indexes.first, let name = source.name(tokens[first]) else { return nil }
        let starts: Set<String> = ["constraint", "primary", "not", "null", "unique", "check", "default", "collate", "references", "generated", "as"]
        var position = 1
        var depth = 0
        var typeEnd = first
        while position < indexes.count {
            let token = tokens[indexes[position]]
            if depth == 0, let word = source.word(token), starts.contains(word) { break }
            if source.isMark(token, "(") { depth += 1 } else if source.isMark(token, ")") { depth -= 1 }
            typeEnd = indexes[position]
            position += 1
        }
        let type = typeEnd == first ? "" : source.text(NSRange(location: tokens[indexes[1]].location, length: tokens[typeEnd].end - tokens[indexes[1]].location))
        let constraints = columnConstraints(Array(indexes[position...]), tokens: tokens, source: source)
        guard let constraints else { return nil }
        return Column(name: name, type: type, constraints: constraints)
    }

    /// A column's constraints, each from its first keyword (or `CONSTRAINT name`) to its last token.
    private static func columnConstraints(_ indexes: [Int], tokens: [SQLiteSource.Token], source: SQLiteSource) -> [ColumnConstraint]? {
        var result: [ColumnConstraint] = []
        var position = 0
        func word(_ offset: Int = 0) -> String? { position + offset < indexes.count ? source.word(tokens[indexes[position + offset]]) : nil }
        func skipParentheses() -> Bool {
            guard position < indexes.count, source.isMark(tokens[indexes[position]], "(") else { return false }
            var depth = 0
            while position < indexes.count {
                let token = tokens[indexes[position]]
                if source.isMark(token, "(") { depth += 1 } else if source.isMark(token, ")") { depth -= 1 }
                position += 1
                if depth == 0 { return true }
            }
            return false
        }
        func skipConflict() {
            if word() == "on", word(1) == "conflict", position + 2 < indexes.count { position += 3 }
        }
        while position < indexes.count {
            var name: String?
            if word() == "constraint" {
                guard position + 1 < indexes.count, let constraintName = source.name(tokens[indexes[position + 1]]) else { return nil }
                name = constraintName
                position += 2
            }
            guard position < indexes.count else { break }
            let start = position
            let kind: ColumnConstraintKind
            switch word() {
            case "primary":
                guard word(1) == "key" else { return nil }
                kind = .primaryKey
                position += 2
                if word() == "asc" || word() == "desc" { position += 1 }
                skipConflict()
                if word() == "autoincrement" { position += 1 }
            case "not":
                guard word(1) == "null" else { return nil }
                kind = .notNull
                position += 2
                skipConflict()
            case "null":
                kind = .null
                position += 1
                skipConflict()
            case "unique":
                kind = .unique
                position += 1
                skipConflict()
            case "check":
                kind = .check
                position += 1
                guard skipParentheses() else { return nil }
            case "default":
                kind = .defaultValue
                position += 1
                guard position < indexes.count else { return nil }
                if source.isMark(tokens[indexes[position]], "(") {
                    guard skipParentheses() else { return nil }
                } else {
                    if source.isMark(tokens[indexes[position]], "-") || source.isMark(tokens[indexes[position]], "+") { position += 1 }
                    position += 1
                }
            case "collate":
                kind = .collate
                position += 2
            case "references":
                kind = .references
                position += 2
                if position < indexes.count, source.isMark(tokens[indexes[position]], "(") { _ = skipParentheses() }
                while position < indexes.count {
                    if word() == "on", ["delete", "update"].contains(word(1) ?? "") {
                        position += 2
                        if word() == "set" || word() == "no" { position += 1 }
                        position += 1
                    } else if word() == "match" {
                        position += 2
                    } else if word() == "not", word(1) == "deferrable" {
                        position += 2
                    } else if word() == "deferrable" {
                        position += 1
                    } else if word() == "initially" {
                        position += 2
                    } else {
                        break
                    }
                }
            case "generated", "as":
                kind = .generated
                if word() == "generated" {
                    guard word(1) == "always", word(2) == "as" else { return nil }
                    position += 3
                } else {
                    position += 1
                }
                guard skipParentheses() else { return nil }
                if word() == "stored" || word() == "virtual" { position += 1 }
            default:
                return nil
            }
            let end = min(position, indexes.count) - 1
            guard end >= start else { return nil }
            let range = NSRange(location: tokens[indexes[start]].location, length: tokens[indexes[end]].end - tokens[indexes[start]].location)
            result.append(ColumnConstraint(kind: kind, name: name, text: source.text(range)))
        }
        return result
    }

    /// Table constraints in one comma-separated item (SQLite lets them follow each other without commas).
    private static func tableConstraints(_ indexes: [Int], tokens: [SQLiteSource.Token], source: SQLiteSource)
        -> [(kind: TableConstraintKind, name: String?, text: String)] {
        var parts: [(kind: TableConstraintKind, name: String?, start: Int, end: Int)] = []
        var position = 0
        var depth = 0
        var name: String?
        var current: (kind: TableConstraintKind, name: String?, start: Int)?
        func close(at end: Int) {
            if let current { parts.append((current.kind, current.name, current.start, end)) }
            current = nil
        }
        while position < indexes.count {
            let token = tokens[indexes[position]]
            if source.isMark(token, "(") { depth += 1 } else if source.isMark(token, ")") { depth -= 1 }
            if depth == 0, let word = source.word(token) {
                let kind: TableConstraintKind? = switch word {
                case "primary": .primaryKey
                case "unique": .unique
                case "check": .check
                case "foreign": .foreignKey
                default: nil
                }
                if word == "constraint", position + 1 < indexes.count {
                    close(at: position - 1)
                    name = source.name(tokens[indexes[position + 1]])
                    position += 2
                    continue
                }
                if let kind {
                    close(at: position - 1)
                    current = (kind, name, position)
                    name = nil
                }
            }
            position += 1
        }
        close(at: indexes.count - 1)
        return parts.compactMap { part in
            guard part.end >= part.start else { return nil }
            let range = NSRange(location: tokens[indexes[part.start]].location, length: tokens[indexes[part.end]].end - tokens[indexes[part.start]].location)
            return (part.kind, part.name, source.text(range))
        }
    }

    // MARK: Writing

    /// The CREATE TABLE statement, a column or constraint a line, with the comments as `--` lines: the table's on the
    /// line of the opening parenthesis, a column's after it on its line (or above it, when it has several lines).
    func sql(schema: String?, name: String) -> String {
        var text = "CREATE TABLE " + (schema.map { SQLiteNames.quoted($0) + "." } ?? "") + SQLiteNames.quoted(name) + " ("
        var commentLines = Self.lines(comment)
        if commentLines.count == 1 {
            text += " -- " + commentLines.removeFirst()
        }
        text += "\n"
        for line in commentLines { text += "  -- " + line + "\n" }
        let items: [(text: String, comment: String?)] = columns.map { ($0.definition, $0.comment) }
            + constraints.map { ((($0.name.map { "CONSTRAINT " + SQLiteNames.quoted($0) + " " }) ?? "") + $0.text, $0.comment) }
        for (index, item) in items.enumerated() {
            let lines = Self.lines(item.comment)
            if lines.count > 1 { for line in lines { text += "  -- " + line + "\n" } }
            text += "  " + item.text + (index < items.count - 1 ? "," : "")
            if lines.count == 1 { text += " -- " + lines[0] }
            text += "\n"
        }
        text += ")"
        let options = (withoutRowID ? ["WITHOUT ROWID"] : []) + (isStrict ? ["STRICT"] : [])
        if !options.isEmpty { text += " " + options.joined(separator: ", ") }
        return text
    }

    /// A comment's lines, without empty ones at either end.
    static func lines(_ comment: String?) -> [String] {
        guard let comment else { return [] }
        let lines = comment.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        let first = lines.firstIndex { !$0.isEmpty }
        let last = lines.lastIndex { !$0.isEmpty }
        guard let first, let last else { return [] }
        return Array(lines[first...last])
    }
}

extension SQLiteTableDefinition.Column {
    /// The column as a CREATE TABLE writes it.
    var definition: String {
        var text = SQLiteNames.quoted(name)
        if !type.isEmpty { text += " " + type }
        for constraint in constraints {
            text += " " + (constraint.name.map { "CONSTRAINT " + SQLiteNames.quoted($0) + " " } ?? "") + constraint.text
        }
        return text
    }
}
