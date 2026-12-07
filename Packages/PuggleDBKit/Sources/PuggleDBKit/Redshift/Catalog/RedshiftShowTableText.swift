import Foundation

/// What SHOW TABLE's CREATE TABLE says about a table, read back from its text: each column's type, encoding,
/// identity, default and keys, the table's constraints, and its DISTSTYLE, DISTKEY, SORTKEY, ENCODE AUTO and BACKUP.
///
/// SHOW TABLE (dg/r_SHOW_TABLE.html) writes, for example:
/// ```
/// CREATE TABLE public.sales (
///     salesid integer NOT NULL ENCODE az64,
///     listid integer NOT NULL ENCODE az64 distkey,
///     id bigint IDENTITY(1,1) ENCODE az64,
///     PRIMARY KEY (salesid)
/// )
/// DISTSTYLE KEY
/// SORTKEY ( dateid );
/// ```
/// It leaves out what a table has by default, so a fact the text doesn't state is nil here, not a default.
struct RedshiftShowTableText: Hashable, Sendable {
    /// One column as the text declares it.
    struct Column: Hashable, Sendable {
        var name: String
        /// The type as written: "integer", "character varying(256)", "numeric(8,2)".
        var type: String
        var isNullable = true
        var defaultExpression: String?
        var identity = RelationalColumnInfo.Identity.none
        var identitySeed: String?
        var identityIncrement: String?
        var encoding: String?
        var isDistributionKey = false
        /// The column says SORTKEY by itself: the table's sort key is this column.
        var isSortKey = false
        var collation: String?
        var isPrimaryKey = false
        var isUnique = false
        /// REFERENCES on the column.
        var references: Reference?
    }

    /// A column's REFERENCES: the table's name in its parts as written, and its columns when given.
    struct Reference: Hashable, Sendable {
        var table: [String]
        var columns: [String]
    }

    /// A table constraint, or a column's PRIMARY KEY, UNIQUE or REFERENCES made into one.
    struct Constraint: Hashable, Sendable {
        /// Its name when the text gives one (`CONSTRAINT name …`).
        var name: String?
        var kind: RelationalConstraint.Kind
        var columns: [String]
        /// A foreign key's table, in its parts as written (`listing`, `public.listing`), and its columns when given.
        var referencedTable: [String] = []
        var referencedColumns: [String] = []
        /// The constraint as written, without its name: "PRIMARY KEY (salesid)".
        var definition: String
    }

    /// The table's name in its parts, as written.
    var name: [String] = []
    var isTemporary = false
    var columns: [Column] = []
    var constraints: [Constraint] = []
    /// DISTSTYLE with DISTKEY (or a column's own DISTKEY); nil when the text doesn't say.
    var distribution: RedshiftCatalogDistribution?
    /// SORTKEY, COMPOUND SORTKEY, INTERLEAVED SORTKEY or SORTKEY AUTO (or a column's own SORTKEY); nil when the text
    /// doesn't say.
    var sortKey: RedshiftCatalogSortKey?
    /// True for ENCODE AUTO; nil when the text doesn't say.
    var encodesAutomatically: Bool?
    /// False for BACKUP NO, true for BACKUP YES; nil when the text doesn't say.
    var isBackedUp: Bool?

    /// Reads SHOW TABLE's text; nil when it isn't a CREATE TABLE with a column list.
    init?(_ text: String) {
        var reader = TokenReader(RedshiftShowTableText.tokens(in: text), text: text)
        guard reader.skip(word: "CREATE") else { return nil }
        while let token = reader.peek, token.isWord, token.upper != "TABLE" {
            if token.upper.hasPrefix("TEMP") { isTemporary = true }
            reader.advance()
        }
        guard reader.skip(word: "TABLE") else { return nil }
        if reader.peek?.upper == "IF" {
            reader.advance()
            _ = reader.skip(word: "NOT")
            _ = reader.skip(word: "EXISTS")
        }
        name = reader.nameParts()
        guard !name.isEmpty, reader.skip(punctuation: "(") else { return nil }
        for item in reader.items() {
            read(item: item, text: text)
        }
        readTableAttributes(&reader)
        let columnKeys = columns.filter(\.isSortKey).map(\.name)
        if sortKey == nil, !columnKeys.isEmpty { sortKey = RedshiftCatalogSortKey(style: .compound, columns: columnKeys) }
        if let key = columns.first(where: \.isDistributionKey)?.name {
            if distribution == nil {
                distribution = RedshiftCatalogDistribution(style: .key, key: key)
            } else if distribution?.style == .key, distribution?.key == nil {
                distribution?.key = key
            }
        }
    }

    /// The column with this name, scalar by scalar.
    func column(_ name: String) -> Column? {
        columns.first { ScalarName.same($0.name, name) }
    }

    /// A constraint as `pg_get_constraintdef` writes it: "PRIMARY KEY (id)", "UNIQUE (a, b)",
    /// "FOREIGN KEY (customer_id) REFERENCES customers(id)". Nil for anything else.
    static func constraint(definition text: String) -> Constraint? {
        var reader = TokenReader(tokens(in: text), text: text)
        guard var constraint = constraint(&reader) else { return nil }
        constraint.definition = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return constraint
    }

    // MARK: Items

    private mutating func read(item tokens: [Token], text: String) {
        guard let first = tokens.first else { return }
        var reader = TokenReader(tokens, text: text)
        if first.isWord, ["CONSTRAINT", "PRIMARY", "UNIQUE", "FOREIGN", "CHECK"].contains(first.upper) {
            var name: String?
            if reader.skip(word: "CONSTRAINT") {
                name = reader.nameParts().last
            }
            let start = reader.peek?.range.lowerBound
            guard let constraint = Self.constraint(&reader) else { return }
            var made = constraint
            made.name = name
            if let start, let end = tokens.last?.range.upperBound {
                made.definition = String(text[start..<end])
            }
            constraints.append(made)
            return
        }
        guard let columnName = reader.nextName() else { return }
        var column = Column(name: columnName, type: "")
        let typeStart = reader.peek?.range.lowerBound
        var typeEnd = typeStart
        while let token = reader.peek, !(token.isWord && Self.columnWords.contains(token.upper)) {
            if token.isPunctuation("(") {
                typeEnd = reader.parenthesized()?.range.upperBound ?? typeEnd
            } else {
                typeEnd = token.range.upperBound
                reader.advance()
            }
        }
        if let typeStart, let typeEnd, typeStart < typeEnd {
            column.type = String(text[typeStart..<typeEnd])
        }
        while let token = reader.peek {
            reader.advance()
            switch token.upper {
            case "NOT":
                if reader.skip(word: "NULL") { column.isNullable = false }
            case "NULL":
                column.isNullable = true
            case "DEFAULT":
                column.defaultExpression = reader.expression(until: Self.columnWords)
            case "IDENTITY":
                (column.identitySeed, column.identityIncrement) = Self.seedAndStep(reader.parenthesized()?.inner ?? [])
                column.identity = .always
            case "GENERATED":
                // GENERATED BY DEFAULT AS IDENTITY(seed, step)
                while let word = reader.peek, word.isWord, word.upper != "IDENTITY" { reader.advance() }
                _ = reader.skip(word: "IDENTITY")
                (column.identitySeed, column.identityIncrement) = Self.seedAndStep(reader.parenthesized()?.inner ?? [])
                column.identity = .byDefault
            case "ENCODE":
                column.encoding = reader.nextName()
            case "DISTKEY":
                column.isDistributionKey = true
            case "SORTKEY":
                column.isSortKey = true
            case "COLLATE":
                column.collation = reader.nextName()
            case "PRIMARY":
                _ = reader.skip(word: "KEY")
                column.isPrimaryKey = true
            case "UNIQUE":
                column.isUnique = true
            case "REFERENCES":
                let table = reader.nameParts()
                let columns = reader.parenthesized()?.inner.compactMap(\.name) ?? []
                column.references = Reference(table: table, columns: columns)
            default:
                break
            }
        }
        columns.append(column)
        let quoted = RedshiftCatalogNames.quotedIfNeeded(column.name)
        if column.isPrimaryKey {
            constraints.append(Constraint(kind: .primaryKey, columns: [column.name], definition: "PRIMARY KEY (\(quoted))"))
        }
        if column.isUnique {
            constraints.append(Constraint(kind: .unique, columns: [column.name], definition: "UNIQUE (\(quoted))"))
        }
        if let references = column.references {
            var definition = "FOREIGN KEY (\(quoted)) REFERENCES " + references.table.map(RedshiftCatalogNames.quotedIfNeeded).joined(separator: ".")
            if !references.columns.isEmpty { definition += "(" + references.columns.map(RedshiftCatalogNames.quotedIfNeeded).joined(separator: ", ") + ")" }
            constraints.append(Constraint(kind: .foreignKey, columns: [column.name], referencedTable: references.table,
                                          referencedColumns: references.columns, definition: definition))
        }
    }

    /// Words that end a column's type, and each of its attributes.
    private static let columnWords: Set<String> = ["NOT", "NULL", "DEFAULT", "IDENTITY", "GENERATED", "ENCODE", "DISTKEY", "SORTKEY", "COLLATE",
                                                   "PRIMARY", "UNIQUE", "REFERENCES", "CONSTRAINT"]

    private static func constraint(_ reader: inout TokenReader) -> Constraint? {
        guard let word = reader.peek?.upper else { return nil }
        reader.advance()
        switch word {
        case "PRIMARY":
            _ = reader.skip(word: "KEY")
            let columns = reader.parenthesized()?.inner.compactMap(\.name) ?? []
            return Constraint(kind: .primaryKey, columns: columns, definition: "")
        case "UNIQUE":
            let columns = reader.parenthesized()?.inner.compactMap(\.name) ?? []
            return Constraint(kind: .unique, columns: columns, definition: "")
        case "FOREIGN":
            _ = reader.skip(word: "KEY")
            let columns = reader.parenthesized()?.inner.compactMap(\.name) ?? []
            guard reader.skip(word: "REFERENCES") else { return nil }
            let table = reader.nameParts()
            let referenced = reader.parenthesized()?.inner.compactMap(\.name) ?? []
            return Constraint(kind: .foreignKey, columns: columns, referencedTable: table, referencedColumns: referenced, definition: "")
        default:
            return nil
        }
    }

    /// `seed, step` from IDENTITY's parentheses: "1" and "1", or "-5" and "2".
    private static func seedAndStep(_ tokens: [Token]) -> (String?, String?) {
        var parts: [String] = [""]
        for token in tokens {
            if token.isPunctuation(",") {
                parts.append("")
            } else {
                parts[parts.count - 1] += token.text
            }
        }
        let seed = parts.first.flatMap { $0.isEmpty ? nil : $0 }
        let step = parts.count > 1 && !parts[1].isEmpty ? parts[1] : nil
        return (seed, step)
    }

    // MARK: Table attributes

    private mutating func readTableAttributes(_ reader: inout TokenReader) {
        var sortStyle = RedshiftCatalogSortKey.Style.compound
        while let token = reader.peek {
            reader.advance()
            switch token.upper {
            case "BACKUP":
                if let value = reader.peek?.upper {
                    reader.advance()
                    isBackedUp = value != "NO"
                }
            case "DISTSTYLE":
                if let value = reader.peek?.upper, let style = RedshiftCatalogDistribution.Style(rawValue: value) {
                    reader.advance()
                    distribution = RedshiftCatalogDistribution(style: style, key: distribution?.key)
                }
            case "DISTKEY":
                if let key = reader.parenthesized()?.inner.compactMap(\.name).first {
                    distribution = RedshiftCatalogDistribution(style: .key, key: key)
                }
            case "COMPOUND":
                sortStyle = .compound
            case "INTERLEAVED":
                sortStyle = .interleaved
            case "SORTKEY":
                if reader.peek?.upper == "AUTO" {
                    reader.advance()
                    sortKey = RedshiftCatalogSortKey(style: .auto)
                } else if reader.peek?.upper == "NONE" {
                    reader.advance()
                    sortKey = RedshiftCatalogSortKey.none
                } else {
                    let columns = reader.parenthesized()?.inner.compactMap(\.name) ?? []
                    sortKey = RedshiftCatalogSortKey(style: sortStyle, columns: columns)
                }
            case "ENCODE":
                if reader.peek?.upper == "AUTO" {
                    reader.advance()
                    encodesAutomatically = true
                }
            default:
                break
            }
        }
    }

    // MARK: Tokens

    /// A word, a name in double quotes, a string, a number or a punctuation mark, with where it is in the text.
    struct Token: Hashable, Sendable {
        enum Kind: Hashable, Sendable {
            case word, quotedName, string, number, punctuation
        }

        var kind: Kind
        /// The token's text as written.
        var text: String
        var range: Range<String.Index>

        var isWord: Bool { kind == .word }
        /// A word's text in upper case; empty for any other token.
        var upper: String { kind == .word ? text.uppercased() : "" }

        /// The name a word or a quoted name stands for; nil for any other token.
        var name: String? {
            switch kind {
            case .word: text
            case .quotedName: RedshiftCatalogNames.unquoted(text)
            default: nil
            }
        }

        func isPunctuation(_ mark: Character) -> Bool { kind == .punctuation && text.first == mark }
    }

    static func tokens(in text: String) -> [Token] {
        var tokens: [Token] = []
        var index = text.startIndex
        func isWordCharacter(_ character: Character) -> Bool {
            character.isLetter || character.isNumber || character == "_" || character == "$"
        }
        while index < text.endIndex {
            let character = text[index]
            if character.isWhitespace {
                index = text.index(after: index)
                continue
            }
            let start = index
            let kind: Token.Kind
            if character == "-", text[index...].hasPrefix("--") {
                while index < text.endIndex, !text[index].isNewline { index = text.index(after: index) }
                continue
            } else if character == "\"" || character == "'" {
                kind = character == "\"" ? .quotedName : .string
                index = text.index(after: index)
                while index < text.endIndex {
                    let next = text[index]
                    index = text.index(after: index)
                    if next == "\\", character == "'", index < text.endIndex {
                        index = text.index(after: index)
                    } else if next == character {
                        if index < text.endIndex, text[index] == character {
                            index = text.index(after: index)
                        } else {
                            break
                        }
                    }
                }
            } else if character.isNumber || (character == "-" && text.index(after: index) < text.endIndex && text[text.index(after: index)].isNumber) {
                kind = .number
                index = text.index(after: index)
                while index < text.endIndex, text[index].isNumber || text[index] == "." { index = text.index(after: index) }
            } else if isWordCharacter(character) {
                kind = .word
                while index < text.endIndex, isWordCharacter(text[index]) { index = text.index(after: index) }
            } else {
                kind = .punctuation
                index = text.index(after: index)
                if character == ":", index < text.endIndex, text[index] == ":" { index = text.index(after: index) }
            }
            tokens.append(Token(kind: kind, text: String(text[start..<index]), range: start..<index))
        }
        return tokens
    }

    /// Reads tokens in order.
    struct TokenReader {
        private let tokens: [Token]
        private let text: String
        private var position = 0

        init(_ tokens: [Token], text: String) {
            self.tokens = tokens
            self.text = text
        }

        var peek: Token? { position < tokens.count ? tokens[position] : nil }

        mutating func advance() {
            position += 1
        }

        /// Skips a word when it's next.
        mutating func skip(word: String) -> Bool {
            guard peek?.upper == word else { return false }
            advance()
            return true
        }

        mutating func skip(punctuation mark: Character) -> Bool {
            guard peek?.isPunctuation(mark) == true else { return false }
            advance()
            return true
        }

        /// The next word or quoted name, as a name.
        mutating func nextName() -> String? {
            guard let name = peek?.name else { return nil }
            advance()
            return name
        }

        /// A dotted name's parts: `public.sales` is `public` and `sales`.
        mutating func nameParts() -> [String] {
            var parts: [String] = []
            while let name = nextName() {
                parts.append(name)
                guard skip(punctuation: ".") else { break }
            }
            return parts
        }

        /// The tokens inside the parentheses that come next, and where they end; nil when no parenthesis is next.
        mutating func parenthesized() -> (inner: [Token], range: Range<String.Index>)? {
            guard let open = peek, open.isPunctuation("(") else { return nil }
            var depth = 0
            var index = position
            while index < tokens.count {
                if tokens[index].isPunctuation("(") { depth += 1 }
                if tokens[index].isPunctuation(")") {
                    depth -= 1
                    if depth == 0 {
                        let inner = Array(tokens[(position + 1)..<index])
                        let range = open.range.lowerBound..<tokens[index].range.upperBound
                        position = index + 1
                        return (inner, range)
                    }
                }
                index += 1
            }
            let inner = Array(tokens[(position + 1)...])
            position = tokens.count
            return (inner, open.range.lowerBound..<(inner.last?.range.upperBound ?? open.range.upperBound))
        }

        /// The text of an expression, up to one of `words` outside parentheses or the end.
        mutating func expression(until words: Set<String>) -> String? {
            guard let first = peek else { return nil }
            var end = first.range.upperBound
            var isFirst = true
            while let token = peek, isFirst || !(token.isWord && words.contains(token.upper)) {
                isFirst = false
                if token.isPunctuation("(") {
                    end = parenthesized()?.range.upperBound ?? end
                } else {
                    end = token.range.upperBound
                    advance()
                }
            }
            return String(text[first.range.lowerBound..<end])
        }

        /// The items of the list whose `(` was just read, split at commas outside parentheses; reads past its `)`.
        mutating func items() -> [[Token]] {
            var items: [[Token]] = []
            var current: [Token] = []
            var depth = 0
            while let token = peek {
                advance()
                if token.isPunctuation("(") { depth += 1 }
                if token.isPunctuation(")") {
                    if depth == 0 { break }
                    depth -= 1
                }
                if token.isPunctuation(","), depth == 0 {
                    items.append(current)
                    current = []
                    continue
                }
                current.append(token)
            }
            if !current.isEmpty { items.append(current) }
            return items
        }
    }
}
