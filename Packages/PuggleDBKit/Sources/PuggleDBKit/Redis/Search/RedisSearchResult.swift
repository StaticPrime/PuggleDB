import Foundation

// MARK: Fields of a result

/// One field of a search result or an aggregation row: its name (bytes) and value. Values are bulk strings (bytes) in
/// search results; aggregation rows can also hold lists (`TOLIST`) and lists of maps (`COLLECT`).
public struct RedisSearchField: Hashable, Sendable {
    /// The field’s name, as bytes.
    public var name: Data
    /// The field’s value.
    public var value: RedisValue

    public init(name: Data, value: RedisValue) {
        self.name = name
        self.value = value
    }

    public init(_ name: String, _ value: RedisValue) {
        self.init(name: Data(name.utf8), value: value)
    }

    /// The name as text.
    public var nameText: String { String(decoding: name, as: UTF8.self) }

    /// The value’s bytes, when it’s a string.
    public var data: Data? { value.data }

    /// The value written out as text: strings as they are (bytes that aren’t UTF-8 become U+FFFD), lists in brackets.
    public var text: String { RedisSearchReplyReading.display(value) }

    static func list(_ reply: RedisValue?) -> [RedisSearchField] {
        guard let reply else { return [] }
        if case .map(let pairs) = reply {
            return pairs.map { RedisSearchField(name: $0.key.data ?? Data(($0.key.string ?? "").utf8), value: $0.value) }
        }
        guard let elements = reply.elements else { return [] }
        var fields: [RedisSearchField] = []
        var index = 0
        while index + 1 < elements.count {
            fields.append(RedisSearchField(name: elements[index].data ?? Data((elements[index].string ?? "").utf8), value: elements[index + 1]))
            index += 2
        }
        return fields
    }
}

// MARK: FT.SEARCH

/// What a search reply holds for each document, which RESP2 doesn’t say: the reply is a flat list, and how many
/// elements each document takes depends on the command’s options.
public struct RedisSearchReplyShape: Hashable, Sendable {
    /// Documents come with their fields (not after `NOCONTENT` or `RETURN 0`).
    public var hasContent: Bool
    /// Each document has a score (`WITHSCORES`).
    public var withScores: Bool
    /// The score comes with an explanation (`EXPLAINSCORE`, with `WITHSCORES`).
    public var explainsScores: Bool
    /// Each document has a payload (`WITHPAYLOADS`).
    public var withPayloads: Bool
    /// Each document has its sort key (`WITHSORTKEYS`).
    public var withSortKeys: Bool

    public init(hasContent: Bool = true, withScores: Bool = false, explainsScores: Bool = false, withPayloads: Bool = false, withSortKeys: Bool = false) {
        self.hasContent = hasContent
        self.withScores = withScores
        self.explainsScores = explainsScores
        self.withPayloads = withPayloads
        self.withSortKeys = withSortKeys
    }

    /// The shape an `FT.SEARCH` command asks for (or the search an `FT.PROFILE … SEARCH` profiles), found by reading
    /// its options by their grammar. Options that can’t be read leave the default shape.
    public init(command: RedisCommand) {
        self.init()
        var arguments = command.arguments
        if let profiled = RedisSearchCommandReading.profiledCommand(arguments) { arguments = profiled.arguments }
        guard arguments.count >= 3, let options = try? RedisSearchCommandReading.searchOptions(Array(arguments.dropFirst(3))) else { return }
        for option in options {
            switch option.name {
            case "NOCONTENT": hasContent = false
            case "WITHSCORES": withScores = true
            case "EXPLAINSCORE": explainsScores = true
            case "WITHPAYLOADS": withPayloads = true
            case "WITHSORTKEYS": withSortKeys = true
            case "RETURN" where option.text(0) == "0": hasContent = false
            default: break
            }
        }
        if explainsScores { withScores = true }
    }
}

/// A score’s explanation (`EXPLAINSCORE`): how it was worked out, as a tree of steps.
public struct RedisSearchScoreExplanation: Hashable, Sendable {
    /// The step, as the server wrote it.
    public var text: String
    /// The steps it’s made of.
    public var children: [RedisSearchScoreExplanation]

    public init(text: String, children: [RedisSearchScoreExplanation] = []) {
        self.text = text
        self.children = children
    }

    /// Reads an explanation: a string, or a string and a list of child explanations.
    init?(_ reply: RedisValue) {
        if let text = reply.string, reply.elements == nil {
            self.init(text: text)
            return
        }
        guard let elements = reply.elements, let text = elements.first?.string else { return nil }
        // After the text comes a list of children, each a string or a [text, children] list of its own.
        var children: [RedisSearchScoreExplanation] = []
        for element in elements.dropFirst() {
            if let list = element.elements {
                children += list.compactMap(RedisSearchScoreExplanation.init)
            } else if let child = RedisSearchScoreExplanation(element) {
                children.append(child)
            }
        }
        self.init(text: text, children: children)
    }
}

/// A document a search found.
public struct RedisSearchDocument: Hashable, Sendable, Identifiable {
    /// Its key (the document ID).
    public var key: RedisKey
    /// Its score, with `WITHSCORES`.
    public var score: Double?
    /// How its score was worked out, with `EXPLAINSCORE`.
    public var scoreExplanation: RedisSearchScoreExplanation?
    /// Its payload, with `WITHPAYLOADS` (deprecated).
    public var payload: Data?
    /// The value it was sorted by (`#5` for a number, `$text` for text), with `WITHSORTKEYS`.
    public var sortKey: String?
    /// Its fields, in the order the server sent them. A JSON document returned whole is one field named `$`.
    public var fields: [RedisSearchField]

    public var id: RedisKey { key }

    public init(key: RedisKey, score: Double? = nil, scoreExplanation: RedisSearchScoreExplanation? = nil, payload: Data? = nil,
                sortKey: String? = nil, fields: [RedisSearchField] = []) {
        self.key = key
        self.score = score
        self.scoreExplanation = scoreExplanation
        self.payload = payload
        self.sortKey = sortKey
        self.fields = fields
    }

    /// The value of the field with this name.
    public func value(_ name: String) -> RedisValue? {
        let bytes = Data(name.utf8)
        return fields.first { $0.name == bytes }?.value
    }
}

/// What `FT.SEARCH` found: the total number of matches and the page of documents it returned.
public struct RedisSearchResult: Hashable, Sendable {
    /// How many documents match in all (not just this page).
    public var total: Int64
    /// The documents on this page, in order.
    public var documents: [RedisSearchDocument]
    /// What the server warned about (RESP3), such as a timeout that cut the search short.
    public var warnings: [String]

    public init(total: Int64, documents: [RedisSearchDocument] = [], warnings: [String] = []) {
        self.total = total
        self.documents = documents
        self.warnings = warnings
    }

    /// Reads the reply to `command` (an `FT.SEARCH`, or an `FT.PROFILE … SEARCH`’s results).
    public init(reply: RedisValue, command: RedisCommand) throws {
        try self.init(reply: reply, shape: RedisSearchReplyShape(command: command))
    }

    /// Reads a search reply: RESP3’s map (`total_results`, `results`, `warning`), or RESP2’s flat list read with
    /// `shape`.
    public init(reply: RedisValue, shape: RedisSearchReplyShape) throws {
        if case .map = reply {
            let pairs = RedisSearchReplyReading.pairs(reply) ?? []
            total = RedisSearchReplyReading.integer(RedisSearchReplyReading.value("total_results", in: pairs)) ?? 0
            warnings = RedisSearchReplyReading.strings(RedisSearchReplyReading.value("warning", in: pairs))
            documents = (RedisSearchReplyReading.value("results", in: pairs)?.elements ?? []).compactMap(RedisSearchResult.document)
            return
        }
        guard let elements = reply.elements, let first = elements.first, let total = RedisSearchReplyReading.integer(first) else {
            throw RedisSearchReplyReading.invalid("the number of results")
        }
        self.total = total
        warnings = []
        documents = []
        var index = 1
        while index < elements.count {
            guard let key = elements[index].data else { throw RedisSearchReplyReading.invalid("a document’s key") }
            index += 1
            var document = RedisSearchDocument(key: RedisKey(key))
            if shape.withScores, index < elements.count {
                let score = elements[index]
                index += 1
                if let parts = score.elements, shape.explainsScores || parts.count == 2 {
                    document.score = parts.first.flatMap(RedisSearchReplyReading.number)
                    document.scoreExplanation = parts.count > 1 ? RedisSearchScoreExplanation(parts[1]) : nil
                } else {
                    document.score = RedisSearchReplyReading.number(score)
                }
            }
            if shape.withPayloads, index < elements.count {
                document.payload = elements[index].data
                index += 1
            }
            if shape.withSortKeys, index < elements.count {
                document.sortKey = elements[index].string
                index += 1
            }
            if shape.hasContent, index < elements.count {
                document.fields = RedisSearchField.list(elements[index])
                index += 1
            }
            documents.append(document)
        }
    }

    private static func document(_ reply: RedisValue) -> RedisSearchDocument? {
        guard let pairs = RedisSearchReplyReading.pairs(reply),
              let id = RedisSearchReplyReading.value("id", in: pairs)?.data else { return nil }
        var document = RedisSearchDocument(key: RedisKey(id))
        if let score = RedisSearchReplyReading.value("score", in: pairs) {
            if let parts = score.elements {
                document.score = parts.first.flatMap(RedisSearchReplyReading.number)
                document.scoreExplanation = parts.count > 1 ? RedisSearchScoreExplanation(parts[1]) : nil
            } else {
                document.score = RedisSearchReplyReading.number(score)
            }
        }
        document.payload = RedisSearchReplyReading.value("payload", in: pairs)?.data
        document.sortKey = RedisSearchReplyReading.value("sortkey", in: pairs)?.string
        document.fields = RedisSearchField.list(RedisSearchReplyReading.value("extra_attributes", in: pairs))
        if let values = RedisSearchReplyReading.value("values", in: pairs)?.elements, !values.isEmpty {
            document.fields += RedisSearchField.list(.array(values))
        }
        return document
    }

    /// The result as a table: the key, then the score, payload and sort key when there are any, then each field in
    /// the order first seen.
    public var table: RedisSearchTable {
        var table = RedisSearchTable(columns: [RedisSearchTable.Column(name: Data("id".utf8), title: "Key", role: .key)], total: total)
        if documents.contains(where: { $0.score != nil }) { table.columns.append(.init(name: Data("score".utf8), title: "Score", role: .score)) }
        if documents.contains(where: { $0.payload != nil }) { table.columns.append(.init(name: Data("payload".utf8), title: "Payload", role: .payload)) }
        if documents.contains(where: { $0.sortKey != nil }) { table.columns.append(.init(name: Data("sortkey".utf8), title: "Sort Key", role: .sortKey)) }
        let fixed = table.columns.count
        var positions: [Data: Int] = [:]
        for document in documents {
            for field in document.fields where positions[field.name] == nil {
                positions[field.name] = table.columns.count
                table.columns.append(.init(name: field.name, title: field.nameText, role: .field))
            }
        }
        table.rows = documents.map { document in
            var row = [RedisValue?](repeating: nil, count: table.columns.count)
            row[0] = .bulk(document.key.bytes)
            for (index, column) in table.columns.prefix(fixed).enumerated() {
                switch column.role {
                case .score: row[index] = document.score.map(RedisValue.double)
                case .payload: row[index] = document.payload.map(RedisValue.bulk)
                case .sortKey: row[index] = document.sortKey.map { RedisValue.bulk(Data($0.utf8)) }
                default: break
                }
            }
            for field in document.fields {
                if let position = positions[field.name] { row[position] = field.value }
            }
            return row
        }
        return table
    }
}

// MARK: FT.AGGREGATE

/// A cursor an aggregation left open (`WITHCURSOR`), for reading its next rows with `FT.CURSOR READ`.
public struct RedisSearchCursor: Hashable, Sendable {
    /// The index the aggregation searched.
    public var index: String
    /// The cursor’s ID.
    public var id: Int64
    /// The server that holds it, in a cluster: cursor reads must go back to it. Nil outside a cluster.
    public var node: RedisNode?

    public init(index: String, id: Int64, node: RedisNode? = nil) {
        self.index = index
        self.id = id
        self.node = node
    }
}

/// What `FT.AGGREGATE` (or `FT.CURSOR READ`) returned: its rows, and the cursor to read more with.
public struct RedisAggregateResult: Hashable, Sendable {
    /// The count the server reported first. It isn’t a reliable total: it can be the number of groups, of rows in this
    /// batch (with a cursor), or 0.
    public var total: Int64
    /// Each row’s fields, in the order the server sent them.
    public var rows: [[RedisSearchField]]
    /// With `WITHCURSOR`: the ID to read the next batch with, 0 when there’s no more. Nil without a cursor.
    public var cursorID: Int64?
    /// What the server warned about (RESP3).
    public var warnings: [String]

    public init(total: Int64 = 0, rows: [[RedisSearchField]] = [], cursorID: Int64? = nil, warnings: [String] = []) {
        self.total = total
        self.rows = rows
        self.cursorID = cursorID
        self.warnings = warnings
    }

    /// Reads an aggregation reply: RESP2’s `[total, row…]` or, with a cursor, `[[total, row…], cursor]`; RESP3’s map,
    /// or `[map, cursor]`.
    public init(reply: RedisValue) throws {
        var body = reply
        var cursor: Int64?
        if let elements = reply.elements, elements.count == 2, case .map = elements[0], let id = RedisSearchReplyReading.integer(elements[1]) {
            body = elements[0]
            cursor = id
        } else if let elements = reply.elements, elements.count == 2, let inner = elements[0].elements, inner.first?.int != nil,
                  let id = RedisSearchReplyReading.integer(elements[1]) {
            body = elements[0]
            cursor = id
        }
        if case .map = body {
            let pairs = RedisSearchReplyReading.pairs(body) ?? []
            total = RedisSearchReplyReading.integer(RedisSearchReplyReading.value("total_results", in: pairs)) ?? 0
            warnings = RedisSearchReplyReading.strings(RedisSearchReplyReading.value("warning", in: pairs))
            rows = (RedisSearchReplyReading.value("results", in: pairs)?.elements ?? []).map { row in
                let rowPairs = RedisSearchReplyReading.pairs(row) ?? []
                var fields = RedisSearchField.list(RedisSearchReplyReading.value("extra_attributes", in: rowPairs))
                if let values = RedisSearchReplyReading.value("values", in: rowPairs)?.elements, !values.isEmpty {
                    fields += RedisSearchField.list(.array(values))
                }
                return fields
            }
            cursorID = cursor
            return
        }
        guard let elements = body.elements, let first = elements.first, let total = RedisSearchReplyReading.integer(first) else {
            throw RedisSearchReplyReading.invalid("the number of rows")
        }
        self.total = total
        rows = elements.dropFirst().map(RedisSearchField.list)
        cursorID = cursor
        warnings = []
    }

    /// Whether a cursor has more rows to read.
    public var hasMore: Bool { (cursorID ?? 0) != 0 }

    /// The rows as a table, with a column for each field name in the order first seen.
    public var table: RedisSearchTable {
        RedisSearchTable(rows: rows, total: nil, cursor: cursorID)
    }
}

/// An aggregation’s rows and, when it left one open, its cursor (with the server that holds it).
public struct RedisAggregatePage: Hashable, Sendable {
    /// The rows.
    public var result: RedisAggregateResult
    /// The cursor to read more with; nil without `WITHCURSOR` or when every row has been read.
    public var cursor: RedisSearchCursor?

    public init(result: RedisAggregateResult, cursor: RedisSearchCursor? = nil) {
        self.result = result
        self.cursor = cursor
    }
}

// MARK: FT.HYBRID

/// What `FT.HYBRID` (Redis 8.4 and later) returned: rows ranked by a text search and a vector search together. Each
/// row has the document’s key (`__key`) and combined score (`__score`) unless `LOAD` chose other fields.
public struct RedisSearchHybridResult: Hashable, Sendable {
    /// How many documents matched in all.
    public var total: Int64
    /// Each row’s fields, in order.
    public var rows: [[RedisSearchField]]
    /// What the server warned about.
    public var warnings: [String]
    /// How long it took, in milliseconds, as the server reported.
    public var executionTime: Double?

    public init(total: Int64 = 0, rows: [[RedisSearchField]] = [], warnings: [String] = [], executionTime: Double? = nil) {
        self.total = total
        self.rows = rows
        self.warnings = warnings
        self.executionTime = executionTime
    }

    /// Reads the reply: a RESP2 key-value list or a RESP3 map (`total_results`, `results`, `warnings`,
    /// `execution_time`). Anything after the pairs (a profile) is ignored here.
    public init(reply: RedisValue) throws {
        var pairs: [(key: String, value: RedisValue)]
        if case .map = reply {
            pairs = RedisSearchReplyReading.pairs(reply) ?? []
        } else if var elements = reply.elements {
            if !elements.count.isMultiple(of: 2) { elements.removeLast() }
            pairs = RedisSearchReplyReading.pairs(.array(elements)) ?? []
        } else {
            throw RedisSearchReplyReading.invalid("total_results")
        }
        guard let total = RedisSearchReplyReading.integer(RedisSearchReplyReading.value("total_results", in: pairs)) else {
            throw RedisSearchReplyReading.invalid("total_results")
        }
        self.total = total
        rows = (RedisSearchReplyReading.value("results", in: pairs)?.elements ?? []).map(RedisSearchField.list)
        warnings = RedisSearchReplyReading.strings(RedisSearchReplyReading.value("warnings", in: pairs))
        executionTime = RedisSearchReplyReading.number(RedisSearchReplyReading.value("execution_time", in: pairs))
    }

    /// Each row’s key (`__key`), when the rows have one.
    public var keys: [RedisKey?] {
        rows.map { row in row.first { $0.nameText == "__key" }?.data.map(RedisKey.init) }
    }

    /// The rows as a table, with a column for each field name in the order first seen.
    public var table: RedisSearchTable {
        RedisSearchTable(rows: rows, total: total, cursor: nil)
    }
}

// MARK: Tables

/// Results as a table: columns in the order first seen, and each row’s value per column (nil where a row lacks it).
public struct RedisSearchTable: Hashable, Sendable {
    /// What a column holds.
    public enum Role: String, Hashable, Sendable {
        /// The document’s key.
        case key
        /// The document’s score.
        case score
        /// The document’s payload.
        case payload
        /// The value it was sorted by.
        case sortKey
        /// One of its fields.
        case field
    }

    /// One column.
    public struct Column: Hashable, Sendable {
        /// The field’s name, as bytes.
        public var name: Data
        /// The header: the field’s name as text, or “Key”, “Score”…
        public var title: String
        /// What it holds.
        public var role: Role

        public init(name: Data, title: String, role: Role) {
            self.name = name
            self.title = title
            self.role = role
        }
    }

    /// The columns, key and score first, then fields in the order first seen.
    public var columns: [Column]
    /// Each row’s values, one per column.
    public var rows: [[RedisValue?]]
    /// How many results match in all, when the server said.
    public var total: Int64?
    /// An aggregation’s cursor, when it left one open.
    public var cursor: Int64?

    public init(columns: [Column] = [], rows: [[RedisValue?]] = [], total: Int64? = nil, cursor: Int64? = nil) {
        self.columns = columns
        self.rows = rows
        self.total = total
        self.cursor = cursor
    }

    /// A table of rows of fields, with a column for each name in the order first seen.
    public init(rows fieldRows: [[RedisSearchField]], total: Int64?, cursor: Int64?) {
        var columns: [Column] = []
        var positions: [Data: Int] = [:]
        for row in fieldRows {
            for field in row where positions[field.name] == nil {
                positions[field.name] = columns.count
                let role: Role = field.nameText == "__key" ? .key : field.nameText == "__score" ? .score : .field
                columns.append(Column(name: field.name, title: field.nameText, role: role))
            }
        }
        let rows = fieldRows.map { row in
            var cells = [RedisValue?](repeating: nil, count: columns.count)
            for field in row {
                if let position = positions[field.name] { cells[position] = field.value }
            }
            return cells
        }
        self.init(columns: columns, rows: rows, total: total, cursor: cursor)
    }

    /// A cell’s text, for showing and copying: nil for a missing value.
    public func text(row: Int, column: Int) -> String? {
        guard row < rows.count, column < rows[row].count, let value = rows[row][column] else { return nil }
        return RedisSearchReplyReading.display(value)
    }
}
