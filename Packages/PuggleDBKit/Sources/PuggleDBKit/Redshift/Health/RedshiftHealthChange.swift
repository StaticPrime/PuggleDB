import Foundation

/// A change Table Health shows before it runs: VACUUM, ANALYZE, ANALYZE COMPRESSION, or an ALTER TABLE that applies a
/// recommendation or new encodings. Its statements each run on their own, on a connection of their own, outside any
/// transaction (VACUUM refuses to run inside one, and commits as it goes), with what it locks, how long it may take and
/// whatever else is worth knowing first.
public struct RedshiftHealthChange: Hashable, Sendable {
    /// The statements, without closing semicolons, in the order they run.
    public var statements: [String]
    /// What it locks, and what other sessions can do meanwhile, in a sentence or two.
    public var locks: String
    /// How long it may take, in a sentence or two; nil when there's nothing useful to say.
    public var duration: String?
    /// Other things worth knowing first, a sentence each.
    public var notes: [String]

    public init(statements: [String], locks: String, duration: String? = nil, notes: [String] = []) {
        self.statements = statements
        self.locks = locks
        self.duration = duration
        self.notes = notes
    }

    /// Everything a review lists under the SQL: the locks, the time, then the notes.
    public var allNotes: [String] {
        [locks] + (duration.map { [$0] } ?? []) + notes
    }
}

/// The one-off changes Table Health applies in place: a recommendation's distribution, sort key or encodings, and the
/// encodings ANALYZE COMPRESSION suggests. Each case is one ALTER TABLE clause.
public enum RedshiftHealthAlteration: Hashable, Sendable {
    /// `ALTER DISTSTYLE EVEN`, `ALL` or `AUTO` (nil).
    case distributionStyle(RedshiftHealthDistribution.Style?)
    /// `ALTER DISTSTYLE KEY DISTKEY column`.
    case distributionKey(String)
    /// `ALTER [COMPOUND] SORTKEY (columns)`; `interleaved` for `ALTER INTERLEAVED SORTKEY`, which Redshift writes only
    /// for tables that have one already.
    case sortKey([String], interleaved: Bool)
    /// `ALTER SORTKEY AUTO`.
    case sortKeyAuto
    /// `ALTER SORTKEY NONE`.
    case sortKeyNone
    /// `ALTER COLUMN column ENCODE encoding`.
    case encoding(column: String, encoding: String)
    /// `ALTER ENCODE AUTO`.
    case encodeAuto

    /// What it does, in words: "Distribute the rows by customer_id", "Sort by dateid, eventid", "Encode qtysold as AZ64".
    public var sentence: String {
        switch self {
        case .distributionStyle(.even?): "Spread the rows evenly across the slices (EVEN)"
        case .distributionStyle(.all?): "Keep a copy of every row on each node (ALL)"
        case .distributionStyle(.key?), .distributionStyle(nil): "Let Redshift choose the distribution (AUTO)"
        case .distributionKey(let column): "Distribute the rows by \(column) (KEY)"
        case .sortKey(let columns, let interleaved): (interleaved ? "Sort by an interleaved key on " : "Sort by ") + columns.joined(separator: ", ")
        case .sortKeyAuto: "Let Redshift choose the sort key (AUTO)"
        case .sortKeyNone: "Remove the sort key"
        case .encoding(let column, let encoding): "Encode \(column) as \(encoding.uppercased())"
        case .encodeAuto: "Let Redshift choose the encodings (ENCODE AUTO)"
        }
    }

    /// Whether it changes the distribution or the sort key, which can't run while a VACUUM works on the table.
    var movesRows: Bool {
        switch self {
        case .distributionStyle, .distributionKey, .sortKey, .sortKeyAuto, .sortKeyNone: true
        case .encoding, .encodeAuto: false
        }
    }
}

/// Writes the in-place ALTER TABLE statements Table Health applies. Structure changes belong to Redshift's DDL area:
/// its in-place builders conform through an adapter, so health never keeps a second copy of them.
public protocol RedshiftHealthAlterWriting: Sendable {
    /// The statements that make `changes` to `table` in place, in order, each run on its own; empty when they can't be
    /// made in place.
    func statements(altering table: RelationalObjectRef, with changes: [RedshiftHealthAlteration]) -> [String]
}

/// One ALTER TABLE statement as Table Health reads it: its table, the changes it makes, and whether it's that
/// statement and nothing else.
public struct RedshiftHealthAlterStatement: Hashable, Sendable {
    public var table: RelationalObjectRef
    /// The changes it makes; empty when it makes others PuggleDB doesn't read.
    public var changes: [RedshiftHealthAlteration]
    /// It's one ALTER TABLE statement, nothing before or after it, so it can run as it's written.
    public var isSingleStatement: Bool

    public init(table: RelationalObjectRef, changes: [RedshiftHealthAlteration], isSingleStatement: Bool) {
        self.table = table
        self.changes = changes
        self.isSingleStatement = isSingleStatement
    }
}

/// Reads the ALTER TABLE statements Redshift writes for its recommendations (SVV_ALTER_TABLE_RECOMMENDATIONS' `ddl`,
/// `ALTER TABLE "sch"."orders" ALTER DISTSTYLE KEY DISTKEY "customer_id"`): the table, each clause, and whether the
/// text holds that statement and nothing else. Strings are read with Redshift's rules, a backslash escaping the next
/// character, so a semicolon inside one doesn't end the statement.
enum RedshiftHealthDDLReader {
    enum Token: Equatable {
        /// A word, in capitals: `ALTER`, `DISTKEY`, or a name written without quotes.
        case word(String, original: String)
        /// A name in double quotes, without them.
        case name(String)
        case symbol(Character)
        case string
    }

    /// The statement's tokens without white space and comments; nil when a quote or a comment isn't closed.
    static func tokens(in text: String) -> [Token]? {
        var tokens: [Token] = []
        let characters = Array(text)
        var index = 0
        func at(_ offset: Int) -> Character? { index + offset < characters.count ? characters[index + offset] : nil }
        while index < characters.count {
            let character = characters[index]
            if character.isWhitespace {
                index += 1
            } else if character == "-", at(1) == "-" {
                while index < characters.count, !characters[index].isNewline { index += 1 }
            } else if character == "/", at(1) == "*" {
                var depth = 0
                repeat {
                    if characters[index] == "/", at(1) == "*" {
                        depth += 1
                        index += 2
                    } else if characters[index] == "*", at(1) == "/" {
                        depth -= 1
                        index += 2
                    } else {
                        index += 1
                    }
                } while depth > 0 && index < characters.count
                if depth > 0 { return nil }
            } else if character == "\"" {
                var name = ""
                index += 1
                var closed = false
                while index < characters.count {
                    if characters[index] == "\"" {
                        if at(1) == "\"" {
                            name.append("\"")
                            index += 2
                            continue
                        }
                        closed = true
                        index += 1
                        break
                    }
                    name.append(characters[index])
                    index += 1
                }
                guard closed else { return nil }
                tokens.append(.name(name))
            } else if character == "'" {
                index += 1
                var closed = false
                while index < characters.count {
                    if characters[index] == "\\" {
                        index += 2
                        continue
                    }
                    if characters[index] == "'" {
                        if at(1) == "'" {
                            index += 2
                            continue
                        }
                        closed = true
                        index += 1
                        break
                    }
                    index += 1
                }
                guard closed else { return nil }
                tokens.append(.string)
            } else if character.isLetter || character == "_" || character.isNumber {
                var word = ""
                while index < characters.count, characters[index].isLetter || characters[index].isNumber || characters[index] == "_"
                    || characters[index] == "$" {
                    word.append(characters[index])
                    index += 1
                }
                tokens.append(.word(word.uppercased(), original: word))
            } else {
                tokens.append(.symbol(character))
                index += 1
            }
        }
        return tokens
    }

    /// The statement in `ddl`, its table in `database`; nil when it isn't an ALTER TABLE statement.
    static func read(_ ddl: String, database: String) -> RedshiftHealthAlterStatement? {
        guard var tokens = tokens(in: ddl) else { return nil }
        while tokens.last == .symbol(";") { tokens.removeLast() }
        var reader = Reader(tokens: tokens)
        guard reader.word("ALTER"), reader.word("TABLE"), let parts = reader.dottedName(), (1...3).contains(parts.count) else { return nil }
        let table = RelationalObjectRef(database: parts.count == 3 ? parts[0] : database, schema: parts.count >= 2 ? parts[parts.count - 2] : "",
                                        name: parts[parts.count - 1])
        let isSingle = !tokens.contains(.symbol(";"))
        var changes: [RedshiftHealthAlteration] = []
        repeat {
            guard let change = reader.alteration() else {
                return RedshiftHealthAlterStatement(table: table, changes: [], isSingleStatement: isSingle)
            }
            changes.append(change)
        } while reader.symbol(",")
        return RedshiftHealthAlterStatement(table: table, changes: reader.isAtEnd ? changes : [], isSingleStatement: isSingle)
    }

    /// Reading tokens in order.
    struct Reader {
        let tokens: [Token]
        var index = 0

        var isAtEnd: Bool { index >= tokens.count }

        /// Takes the next token when it's the word.
        mutating func word(_ word: String) -> Bool {
            guard index < tokens.count, case .word(let next, _) = tokens[index], next == word else { return false }
            index += 1
            return true
        }

        /// Takes the next token when it's one of the words, and says which.
        mutating func word(in words: [String]) -> String? {
            guard index < tokens.count, case .word(let next, _) = tokens[index], words.contains(next) else { return nil }
            index += 1
            return next
        }

        mutating func symbol(_ symbol: Character) -> Bool {
            guard index < tokens.count, tokens[index] == .symbol(symbol) else { return false }
            index += 1
            return true
        }

        /// A name, quoted or not: a quoted one as it's written, a bare one in lower case, as Redshift folds it.
        mutating func name() -> String? {
            guard index < tokens.count else { return nil }
            switch tokens[index] {
            case .name(let name):
                index += 1
                return name
            case .word(_, let original):
                index += 1
                return original.lowercased()
            default:
                return nil
            }
        }

        /// `a`, `a.b` or `a.b.c`.
        mutating func dottedName() -> [String]? {
            guard let first = name() else { return nil }
            var parts = [first]
            while symbol(".") {
                guard let next = name() else { return nil }
                parts.append(next)
            }
            return parts
        }

        /// One clause; nil for one PuggleDB doesn't read.
        mutating func alteration() -> RedshiftHealthAlteration? {
            guard word("ALTER") else { return nil }
            if word("DISTSTYLE") {
                switch word(in: ["EVEN", "ALL", "AUTO", "KEY"]) {
                case "EVEN": return .distributionStyle(.even)
                case "ALL": return .distributionStyle(.all)
                case "AUTO": return .distributionStyle(nil)
                case "KEY":
                    guard word("DISTKEY"), let column = name() else { return nil }
                    return .distributionKey(column)
                default: return nil
                }
            }
            if word("DISTKEY") {
                return name().map { .distributionKey($0) }
            }
            if word("ENCODE") {
                return word("AUTO") ? .encodeAuto : nil
            }
            if word("COLUMN") {
                guard let column = name(), word("ENCODE"), let encoding = name() else { return nil }
                return .encoding(column: column, encoding: encoding)
            }
            let style = word(in: ["COMPOUND", "INTERLEAVED"])
            guard word("SORTKEY") else { return nil }
            if style == nil {
                if word("AUTO") { return .sortKeyAuto }
                if word("NONE") { return .sortKeyNone }
            }
            guard symbol("(") else { return nil }
            var columns: [String] = []
            repeat {
                guard let column = name() else { return nil }
                columns.append(column)
            } while symbol(",")
            guard symbol(")") else { return nil }
            return .sortKey(columns, interleaved: style == "INTERLEAVED")
        }
    }
}
