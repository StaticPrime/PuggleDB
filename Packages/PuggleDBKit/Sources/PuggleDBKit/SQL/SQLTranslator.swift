import Foundation

// swiftlint:disable file_length type_body_length

/// Turns a SELECT into a find when a find can do it, and an aggregation pipeline otherwise.
///
/// **A find** is a SELECT on one collection whose select list is `*` or columns that are fields (no aliases, no
/// expressions), with ORDER BY on fields, LIMIT and OFFSET; WHERE may be any condition. `*` means no projection, and
/// `_id` is left out unless it's selected. Results keep `_id` (and so can be edited) when it's in them.
///
/// **An aggregation** does the rest, in this order: `$match` for WHERE's conditions as early as they can go (before the
/// joins for those that only use FROM's collection), `$lookup` and `$unwind` for each join, `$group` for GROUP BY,
/// aggregates or DISTINCT, `$match` for HAVING, `$set` for sort keys that are computed, `$sort`, `$skip`, `$limit`,
/// and last the stage that shapes the results: `$project`, or for `*` `$unset` and `$replaceWith`.
///
/// **Columns.** A column that's a field keeps its place in the document (`address.city` gives `{ address: { city } }`;
/// a joined collection's `c.name` gives `{ c: { name } }`). Any other column is named by its alias, or by its SQL as
/// written with each `.` made `_` and a leading `$` made `_` (`COUNT(*)`, `UPPER(name)`). `_id` is in the results
/// only with `*` or when selected.
///
/// **Joins.** FROM's collection's fields stay at the top of each result; a joined collection's document goes in a
/// field named by its alias, or its name when it has none (taking the place of a field of that name). An ON that's one
/// equality of fields is `localField` and
/// `foreignField`; when neither is `_id`, the joined collection's nulls are left out in a `pipeline`, since in SQL NULL
/// matches nothing. Any other ON, and a CROSS JOIN, is a `pipeline` with the left side's fields in `let`; a query
/// document in ON is a condition on the joined collection's own fields. A comma join takes the WHERE conditions that
/// relate it to the collections before it as its ON. INNER JOIN drops rows with no match; LEFT JOIN keeps them, without
/// the joined field.
///
/// **Grouping.** GROUP BY's keys come out as fields named like their columns, not as `_id`: one key is `_id: "$key"`,
/// several are `_id: { key: … }` with a missing value made null, so it groups with nulls as in SQL; the `$project`
/// after works out every column, so they come in the select list's order. Aggregates without
/// GROUP BY give one row even when nothing matches (through `$facet`). COUNT(*) is `$sum: 1`, COUNT(x) counts what
/// isn't NULL, COUNT(DISTINCT x) is the size of an `$addToSet` without NULL; SUM, AVG, MIN and MAX are MongoDB's, so
/// SUM of nothing is 0. DISTINCT is a `$group` on the selected values, then each back under its name.
struct SQLTranslator {
    /// A column of the results.
    struct Column {
        /// Its field in the results; a field selected as it is keeps its path (`address.city`, `c.name`).
        var name: String
        var expression: SQLExpression
        /// A field selected as it is, so `name` is where it is in the documents.
        var isField: Bool
        var range: NSRange
    }

    enum Item {
        /// `*`.
        case all
        /// `c.*`, by collection.
        case allOf(Int)
        case column(Int)
    }

    struct Ordering {
        var expression: SQLExpression
        var isDescending: Bool
        /// The column it names, by alias, number or being the same expression.
        var column: Int?
        var range: NSRange
    }

    private let source: SQLSource
    private let select: SQLSelect
    private let scope: SQLScope
    private var items: [Item] = []
    /// Each entry of the select list as written, resolved (nil for a star), for ORDER BY and GROUP BY by number.
    private var itemExpressions: [SQLExpression?] = []
    private var columns: [Column] = []
    private var orderings: [Ordering] = []
    private var groupKeys: [SQLExpression] = []
    private var filter: SQLExpression?
    private var having: SQLExpression?
    private var joinConditions: [SQLExpression?] = []

    static func translate(_ text: String) throws(SQLError) -> SQLTranslation {
        let source = SQLSource(text)
        let select = try SQLParser.parse(source)
        let translator = try SQLTranslator(source: source, select: select)
        return try translator.translation()
    }

    init(source: SQLSource, select: SQLSelect) throws(SQLError) {
        self.source = source
        self.select = select
        scope = try SQLScope(select, source: source)
        try resolveItems()
        for (index, join) in select.joins.enumerated() {
            let condition = try join.condition.map { condition throws(SQLError) in
                try scope.resolve(condition, allowed: 0...(index + 1))
            }
            try condition.map { condition throws(SQLError) in try refuseAggregates(in: condition, clause: "ON") }
            joinConditions.append(condition)
        }
        filter = try select.filter.map { condition throws(SQLError) in try scope.resolve(condition) }
        try filter.map { condition throws(SQLError) in try refuseAggregates(in: condition, clause: "WHERE") }
        for key in select.groupBy {
            let resolved = try resolveNamedColumn(key, clause: "GROUP BY").expression
            try refuseAggregates(in: resolved, clause: "GROUP BY")
            if !groupKeys.contains(resolved) { groupKeys.append(resolved) }
        }
        having = try select.having.map { condition throws(SQLError) in try scope.resolve(substitutingAliases(in: condition)) }
        for ordering in select.orderBy {
            let (expression, column) = try resolveNamedColumn(ordering.expression, clause: "ORDER BY")
            orderings.append(Ordering(expression: expression, isDescending: ordering.isDescending, column: column,
                                      range: ordering.expression.range))
        }
        try checkAggregates()
    }

    // MARK: Resolving

    private mutating func resolveItems() throws(SQLError) {
        for item in select.items {
            switch item.kind {
            case .all:
                items.append(.all)
                itemExpressions.append(nil)
            case .allOf(let qualifier):
                items.append(.allOf(try scope.source(ofStar: qualifier)))
                itemExpressions.append(nil)
            case .expression(let expression, let alias):
                let resolved = try scope.resolve(expression)
                var name: String
                var isField = false
                if let alias {
                    name = alias.text
                } else if case .field(let field) = resolved.kind, field.isPlainPath {
                    name = scope.prefix(of: field.source) + field.dotted
                    isField = true
                } else if case .field(let field) = resolved.kind {
                    name = Self.fieldName(scope.prefix(of: field.source) + field.dotted)
                } else {
                    name = Self.fieldName(source.normalizedText(of: expression.range))
                }
                let column = Column(name: name, expression: resolved, isField: isField, range: item.range)
                items.append(.column(try place(column)))
                itemExpressions.append(resolved)
            }
        }
    }

    /// Adds a column, returning its index, unless the same field or one holding it is already a column (that one's
    /// index); refuses two columns of one name, or one inside another that isn't a field.
    private mutating func place(_ column: Column) throws(SQLError) -> Int {
        for (index, other) in columns.enumerated() {
            if other.name == column.name {
                if other.isField, column.isField { return index }
                throw source.error("Two columns are named \(column.name): give one of them another name with AS.", at: column.range)
            }
            let (outer, inner) = other.name.count < column.name.count ? (other, column) : (column, other)
            if inner.name.hasPrefix(outer.name + ".") {
                if outer.isField, inner.isField {
                    if inner.name != column.name { columns[index] = column }
                    return index
                }
                throw source.error("\(inner.name) is inside the column \(outer.name): select only one of them.", at: column.range)
            }
        }
        columns.append(column)
        return columns.count - 1
    }

    /// An ORDER BY or GROUP BY entry: a column's number in the select list, a column's name, or an expression.
    private func resolveNamedColumn(_ expression: SQLExpression, clause: String) throws(SQLError) -> (expression: SQLExpression, column: Int?) {
        if let value = expression.literalValue {
            guard let number = value.exactInteger, value.type != .double else {
                throw source.error("\(clause) \(source.text(of: expression.range)) doesn't name a column: use a column, or its number in "
                                   + "the select list like \(clause) 1.", at: expression.range)
            }
            guard number >= 1, number <= select.items.count else {
                throw source.error("\(clause) \(number) is past the select list's \(select.items.count) column"
                                   + (select.items.count == 1 ? "." : "s."), at: expression.range)
            }
            guard let written = itemExpressions[number - 1] else {
                throw source.error("\(clause) \(number) names a *: name a column instead.", at: expression.range)
            }
            return (written, columns.firstIndex { $0.expression == written })
        }
        if case .column(let parts) = expression.kind, parts.count == 1, !parts[0].isIndex {
            let name = parts[0].text
            let match = columns.firstIndex { $0.name == name } ?? columns.firstIndex { $0.name.lowercased() == name.lowercased() && !$0.isField }
            if let match { return (columns[match].expression, match) }
        }
        let resolved = try scope.resolve(substitutingAliases(in: expression))
        return (resolved, columns.firstIndex { $0.expression == resolved })
    }

    /// The expression with each bare name that's a column's alias made that column's expression: `HAVING n > 1` and
    /// `ORDER BY doubled * 2` use the select list's columns, as standard SQL's ORDER BY does with a name on its own.
    private func substitutingAliases(in expression: SQLExpression) throws(SQLError) -> SQLExpression {
        if case .column(let parts) = expression.kind, parts.count == 1, !parts[0].isIndex,
           let column = columns.first(where: { !$0.isField && $0.name == parts[0].text }) {
            return column.expression
        }
        return try expression.mapChildren { child throws(SQLError) in try substitutingAliases(in: child) }
    }

    private func refuseAggregates(in expression: SQLExpression, clause: String) throws(SQLError) {
        try expression.forEach { inner throws(SQLError) in
            if case .function(let call) = inner.kind, call.isAggregate {
                let advice = clause == "WHERE" ? ": conditions on aggregates go in HAVING." : "."
                throw source.error("\(call.name) can't be in \(clause)\(advice)", at: inner.range)
            }
        }
    }

    private var isGrouped: Bool {
        !groupKeys.isEmpty || having != nil || columns.contains { $0.expression.containsAggregate }
            || orderings.contains { $0.expression.containsAggregate }
    }

    private func checkAggregates() throws(SQLError) {
        var all: [SQLExpression] = columns.map(\.expression) + orderings.map(\.expression)
        if let having { all.append(having) }
        for expression in all {
            try expression.forEach { inner throws(SQLError) in
                guard case .function(let call) = inner.kind, call.isAggregate else { return }
                for argument in call.arguments where argument.containsAggregate {
                    throw source.error("\(call.name) can't hold another aggregate.", at: argument.range)
                }
            }
        }
        if isGrouped, let star = select.items.first(where: { if case .expression = $0.kind { return false } else { return true } }) {
            throw source.error("\(source.text(of: star.range)) can't go with GROUP BY or aggregates: list the grouped columns and "
                               + "aggregates instead.", at: star.range)
        }
    }

    // MARK: Translating

    func translation() throws(SQLError) -> SQLTranslation {
        let collection = scope.sources[0].collection
        if let spec = try findSpec() {
            let keepsID = spec.projection.map { $0["_id"] != .int32(0) } ?? true
            return SQLTranslation(collection: collection, query: .find(spec), isEditable: keepsID)
        }
        return SQLTranslation(collection: collection, query: .aggregate(pipeline: try pipeline(), options: AggregateOptions()),
                              isEditable: false)
    }

    private var documents: SQLExpressionWriter {
        SQLExpressionWriter(source: source, access: .documents(prefixes: scope.sources.map(\.prefix)))
    }

    private var hasStar: Bool {
        items.contains { item in
            switch item {
            case .all: true
            case .allOf(let source): source == 0
            case .column: false
            }
        }
    }

    /// The find's spec, or nil when it takes an aggregation.
    private func findSpec() throws(SQLError) -> QuerySpec? {
        guard !scope.isJoin, !isGrouped, !select.isDistinct else { return nil }
        guard hasStar || columns.allSatisfy(\.isField) else { return nil }
        var sort = BSONDocument()
        for ordering in orderings {
            guard case .field(let field) = ordering.expression.kind, field.isPlainPath else { return nil }
            if sort[field.dotted] == nil { sort.append(field.dotted, .int32(ordering.isDescending ? -1 : 1)) }
        }
        var projection: BSONDocument?
        if !hasStar {
            var fields = BSONDocument()
            if !columns.contains(where: { $0.name == "_id" }) { fields.append("_id", .int32(0)) }
            for column in columns { fields.append(column.name, .int32(1)) }
            projection = fields
        }
        return QuerySpec(
            filter: try filter.map { condition throws(SQLError) in try documents.filter(condition).document } ?? [:],
            projection: projection,
            sort: sort.isEmpty ? nil : sort,
            skip: select.offset?.value ?? 0,
            limit: select.limit?.value
        )
    }

    // MARK: Pipelines

    private func pipeline() throws(SQLError) -> [BSONDocument] {
        var stages: [BSONDocument] = []
        var pending = filter.map { SQLExpressionWriter.conjuncts(SQLExpressionWriter.normalized($0)) } ?? []
        func take(joinedBy source: Int, where include: (SQLExpression) -> Bool = { _ in true }) -> [SQLExpression] {
            let taken = pending.filter { latestSource(of: $0) == source && include($0) }
            pending.removeAll { latestSource(of: $0) == source && include($0) }
            return taken
        }
        stages += try match(take(joinedBy: 0))
        for (index, join) in select.joins.enumerated() {
            let joined = index + 1
            var condition = joinConditions[index]
            // A query document in WHERE names fields as the joined documents hold them (c.vip), so it stays after.
            if join.kind == .comma { condition = Self.and(take(joinedBy: joined) { !Self.holdsDocument($0) }) }
            stages += try lookup(join, source: joined, condition: condition)
            stages += try match(take(joinedBy: joined))
        }
        if isGrouped {
            stages += try groupedStages()
        } else if select.isDistinct {
            stages += try distinctStages()
        } else {
            stages += try plainStages()
        }
        return stages
    }

    private func match(_ conditions: [SQLExpression]) throws(SQLError) -> [BSONDocument] {
        guard let condition = Self.and(conditions) else { return [] }
        let filter = try documents.filter(condition)
        guard !filter.clauses.isEmpty else { return [] }
        return [["$match": .document(filter.document)]]
    }

    private static func holdsDocument(_ condition: SQLExpression) -> Bool {
        var found = false
        try? condition.forEach { inner throws(SQLError) in
            if case .document = inner.kind { found = true }
        }
        return found
    }

    private static func and(_ conditions: [SQLExpression]) -> SQLExpression? {
        guard var result = conditions.first else { return nil }
        for condition in conditions.dropFirst() {
            result = SQLExpression(kind: .and(result, condition), range: SQLParser.union(result.range, condition.range))
        }
        return result
    }

    /// The last collection (in join order) a condition uses, so it can run right after that one is joined.
    private func latestSource(of condition: SQLExpression) -> Int {
        var latest = 0
        try? condition.forEach { inner throws(SQLError) in
            switch inner.kind {
            case .field(let field): latest = max(latest, field.source)
            case .document(let document): latest = max(latest, latestSource(of: document))
            default: break
            }
        }
        return latest
    }

    /// A query document's latest collection, by the joined fields its keys name; an operator it can't see into, such
    /// as `$expr`, waits for every join.
    private func latestSource(of document: BSONDocument) -> Int {
        var latest = 0
        for element in document {
            if ["$and", "$or", "$nor"].contains(element.key), case .array(let parts) = element.value {
                for case .document(let part) in parts { latest = max(latest, latestSource(of: part)) }
            } else if element.key.hasPrefix("$") {
                return scope.sources.count - 1
            } else if let first = element.key.split(separator: ".").first,
                      let index = scope.sources.indices.dropFirst().first(where: { scope.sources[$0].prefix == String(first) }) {
                latest = max(latest, index)
            }
        }
        return latest
    }

    // MARK: Joins

    private func lookup(_ join: SQLJoin, source joined: Int, condition: SQLExpression?) throws(SQLError) -> [BSONDocument] {
        let target = scope.sources[joined]
        let field = target.prefix ?? target.qualifier
        var lookup: BSONDocument = ["from": .string(target.collection)]
        if let condition, let (local, foreign) = equality(condition, joining: joined) {
            lookup.append("localField", .string(scope.prefix(of: local.source) + local.dotted))
            lookup.append("foreignField", .string(foreign.dotted))
            let isID: (SQLField) -> Bool = { $0.path == [.field("_id")] }
            if !isID(foreign), !(local.source == 0 && isID(local)) {
                lookup.append("pipeline", .array([.document(["$match": .document([foreign.dotted: .document(["$ne": .null])])])]))
            }
        } else {
            var variables: [SQLField: String] = [:]
            var letDocument = BSONDocument()
            try condition?.forEach { inner throws(SQLError) in
                guard case .field(let field) = inner.kind, field.source != joined, variables[field] == nil else { return }
                let name = variableName(for: field, taken: Set(variables.values))
                variables[field] = name
                letDocument.append(name, try documents.fieldValue(field, at: inner.range))
            }
            if !letDocument.isEmpty { lookup.append("let", .document(letDocument)) }
            let writer = SQLExpressionWriter(source: source, access: .lookup(foreign: joined, variables: variables))
            var pipeline: [BSONValue] = []
            if let condition {
                let filter = try writer.filter(condition)
                if !filter.clauses.isEmpty { pipeline.append(.document(["$match": .document(filter.document)])) }
            }
            lookup.append("pipeline", .array(pipeline))
        }
        lookup.append("as", .string(field))
        let unwind: BSONValue = join.kind == .left
            ? .document(["path": .string("$" + field), "preserveNullAndEmptyArrays": .bool(true)])
            : .string("$" + field)
        return [["$lookup": .document(lookup)], ["$unwind": unwind]]
    }

    /// An ON that's one equality of a field before and a field of the joined collection, as `localField` and
    /// `foreignField`.
    private func equality(_ condition: SQLExpression, joining joined: Int) -> (local: SQLField, foreign: SQLField)? {
        guard case .comparison(.equal, let lhs, let rhs) = condition.kind,
              case .field(let left) = lhs.kind, case .field(let right) = rhs.kind,
              left.isPlainPath, right.isPlainPath else { return nil }
        if right.source == joined, left.source < joined { return (left, right) }
        if left.source == joined, right.source < joined { return (right, left) }
        return nil
    }

    /// A `let` variable's name for a field: its path with `_` between parts (and its collection's alias first when
    /// it's joined), starting with a lowercase letter as MongoDB requires.
    private func variableName(for field: SQLField, taken: Set<String>) -> String {
        let qualifier = field.source == 0 ? [] : [scope.sources[field.source].qualifier]
        var name = Self.identifier((qualifier + field.path.map { part -> String in
            switch part {
            case .field(let name): name
            case .index(let index): String(index)
            }
        }).joined(separator: "_"))
        while name.hasPrefix("_") { name.removeFirst() }
        if let first = name.unicodeScalars.first {
            if ("A"..."Z").contains(first) {
                name = name.prefix(1).lowercased() + name.dropFirst()
            } else if !("a"..."z").contains(first) {
                name = "v" + name
            }
        } else {
            name = "value"
        }
        return Self.unique(name, avoiding: taken)
    }

    // MARK: Plain results

    /// Without grouping: sort keys that are computed are set first, then `$sort`, `$skip`, `$limit`, and the
    /// projection.
    private func plainStages() throws(SQLError) -> [BSONDocument] {
        var stages: [BSONDocument] = []
        var sets = BSONDocument()
        var computed: Set<Int> = []
        var hidden: [String] = []
        if hasStar {
            // The whole documents are the results, with each column that isn't a field set on them.
            for (index, column) in columns.enumerated() where !column.isField {
                sets.append(column.name, try documents.value(column.expression))
                computed.insert(index)
            }
        }
        var sort = BSONDocument()
        let readRoots = referencedRoots()
        for ordering in orderings {
            let key: String
            if case .field(let field) = ordering.expression.kind, field.isPlainPath {
                key = scope.prefix(of: field.source) + field.dotted
            } else if let index = ordering.column, !columns[index].isField, computed.contains(index) || !readRoots.contains(columns[index].name) {
                key = columns[index].name
                if !computed.contains(index) {
                    sets.append(key, try documents.value(columns[index].expression))
                    computed.insert(index)
                }
            } else {
                key = Self.unique("_sort\(hidden.count + 1)", avoiding: Set(columns.map(\.name)).union(readRoots))
                sets.append(key, try documents.value(ordering.expression))
                hidden.append(key)
            }
            if sort[key] == nil { sort.append(key, .int32(ordering.isDescending ? -1 : 1)) }
        }
        if !sets.isEmpty { stages.append(["$set": .document(sets)]) }
        if !sort.isEmpty { stages.append(["$sort": .document(sort)]) }
        stages += windowStages()
        stages += try projectionStages(computed: computed, hidden: hidden)
        return stages
    }

    private func windowStages() -> [BSONDocument] {
        var stages: [BSONDocument] = []
        if let offset = select.offset, offset.value > 0 { stages.append(["$skip": .integer(offset.value)]) }
        if let limit = select.limit { stages.append(["$limit": .integer(limit.value)]) }
        return stages
    }

    /// The first part of every field the statement reads, and the joined collections' fields: names a column can't be
    /// set under before the projection without changing what's read.
    private func referencedRoots() -> Set<String> {
        var roots = Set(scope.sources.compactMap(\.prefix))
        var all: [SQLExpression] = columns.map(\.expression) + orderings.map(\.expression)
        if let filter { all.append(filter) }
        for expression in all {
            try? expression.forEach { inner throws(SQLError) in
                guard case .field(let field) = inner.kind else { return }
                if let prefix = scope.sources[field.source].prefix {
                    roots.insert(prefix)
                } else if case .field(let name)? = field.path.first {
                    roots.insert(name)
                }
            }
        }
        return roots
    }

    /// The stages that shape plain results: a `$project` of the columns, or with `*` the documents as they are, less
    /// hidden sort keys and the joined collections the select list leaves out.
    private func projectionStages(computed: Set<Int>, hidden: [String]) throws(SQLError) -> [BSONDocument] {
        guard hasStar else {
            var project = BSONDocument()
            if !columns.contains(where: { $0.name == "_id" }) { project.append("_id", .int32(0)) }
            var added: Set<Int> = []
            for item in items {
                switch item {
                case .all: break
                case .allOf(let joined): project.append(scope.sources[joined].prefix ?? "", .int32(1))
                case .column(let index):
                    guard added.insert(index).inserted else { continue }
                    let column = columns[index]
                    if column.isField || computed.contains(index) {
                        project.append(column.name, .int32(1))
                    } else {
                        project.append(column.name, Self.projected(try documents.value(column.expression)))
                    }
                }
            }
            return [["$project": .document(project)]]
        }
        var stages: [BSONDocument] = []
        var removed = hidden
        let keepsEverything = items.contains { if case .all = $0 { return true } else { return false } }
        if !keepsEverything {
            var replaced = BSONDocument()
            for joined in scope.sources.indices.dropFirst() {
                let starred = items.contains { if case .allOf(joined) = $0 { return true } else { return false } }
                guard !starred, let prefix = scope.sources[joined].prefix else { continue }
                let fields = columns.filter { $0.isField && $0.name.hasPrefix(prefix + ".") }
                if fields.isEmpty {
                    removed.append(prefix)
                } else {
                    replaced.append(prefix, .document(Self.nestedFields(fields.map { String($0.name.dropFirst(prefix.count + 1)) }, under: prefix)))
                }
            }
            if !replaced.isEmpty {
                stages.append(["$replaceWith": .document(["$mergeObjects": .array([.string("$$ROOT"), .document(replaced)])])])
            }
        }
        if !removed.isEmpty {
            stages.append(["$unset": removed.count == 1 ? .string(removed[0]) : .array(removed.map(BSONValue.string))])
        }
        return stages
    }

    /// `{ name: "$c.name", address: { city: "$c.address.city" } }` for paths under a joined collection's field.
    private static func nestedFields(_ paths: [String], under prefix: String) -> BSONDocument {
        var document = BSONDocument()
        for path in paths {
            insert(path.split(separator: ".").map(String.init)[...], value: .string("$" + prefix + "." + path), into: &document)
        }
        return document
    }

    private static func insert(_ path: ArraySlice<String>, value: BSONValue, into document: inout BSONDocument) {
        guard let first = path.first else { return }
        if path.count == 1 {
            document[first] = value
            return
        }
        var inner = document[first]?.documentValue ?? BSONDocument()
        insert(path.dropFirst(), value: value, into: &inner)
        document[first] = .document(inner)
    }

    /// A column's value in `$project`, where a number or boolean on its own would include or exclude a field.
    private static func projected(_ value: BSONValue) -> BSONValue {
        switch value {
        case .int32, .int64, .double, .decimal128, .bool, .null: .document(["$literal": value])
        default: value
        }
    }

    // MARK: Grouping

    private func groupedStages() throws(SQLError) -> [BSONDocument] {
        var stages: [BSONDocument] = []
        // The keys, under _id.
        var keyNames: [String] = []
        for key in groupKeys {
            let column = columns.first { $0.expression == key }
            let base = column.map { Self.fieldName($0.name) } ?? Self.identifier(source.normalizedText(of: key.range))
            keyNames.append(Self.unique(base.isEmpty ? "key" : base, avoiding: Set(keyNames)))
        }
        let id: BSONValue
        switch groupKeys.count {
        case 0: id = .null
        case 1: id = try documents.value(groupKeys[0])
        default:
            var fields = BSONDocument()
            for (key, name) in zip(groupKeys, keyNames) {
                fields.append(name, .document(["$ifNull": .array([try documents.value(key), .null])]))
            }
            id = .document(fields)
        }
        let keyPaths = groupKeys.count == 1 ? ["_id"] : keyNames.map { "_id." + $0 }

        // The aggregates, each once.
        var calls: [(call: SQLFunctionCall, range: NSRange)] = []
        var all: [SQLExpression] = columns.map(\.expression) + orderings.map(\.expression)
        if let having { all.append(having) }
        for expression in all {
            try expression.forEach(enteringAggregates: false) { inner throws(SQLError) in
                if case .function(let call) = inner.kind, call.isAggregate, !calls.contains(where: { $0.call == call }) {
                    calls.append((call, inner.range))
                }
            }
        }
        var taken: Set<String> = Set(columns.map { String($0.name.split(separator: ".").first ?? "") }).union(["_id"])
        var group: BSONDocument = ["_id": id]
        var defaults = BSONDocument()
        var aggregates: [SQLGroupedColumns.Aggregate] = []
        for (call, range) in calls {
            let ownColumn = columns.first { column in
                if case .function(let found) = column.expression.kind { return found == call }
                return false
            }
            let field: String
            let keepsItsValue = !call.isDistinct || call.name == "MIN" || call.name == "MAX"
            if let ownColumn, keepsItsValue, ownColumn.name != "_id", !ownColumn.name.contains(".") {
                field = ownColumn.name
            } else {
                field = Self.unique(aggregateName(call, range: range), avoiding: taken)
            }
            taken.insert(field)
            let (accumulator, value, empty) = try accumulate(call)
            group.append(field, accumulator)
            defaults.append(field, empty)
            aggregates.append(SQLGroupedColumns.Aggregate(call: call, field: field, value: value(field)))
        }
        if groupKeys.isEmpty {
            // $group makes nothing of no documents, where SQL's aggregates make one row.
            stages.append(["$facet": .document(["result": .array([.document(["$group": .document(group)])])])])
            stages.append(["$replaceWith": .document(["$ifNull": .array([.document(["$first": .string("$result")]), .document(defaults)])])])
        } else {
            stages.append(["$group": .document(group)])
        }

        let keys = Array(zip(groupKeys, keyPaths)).map { (expression: $0.0, path: $0.1) }
        func writer(_ message: @escaping (String) -> String) -> SQLExpressionWriter {
            SQLExpressionWriter(source: source, access: .grouped(SQLGroupedColumns(keys: keys, aggregates: aggregates, ungroupedMessage: message)))
        }
        let selectWriter = writer { "GROUP BY needs every selected column to be grouped or aggregated: \($0) isn't." }
        if let having {
            let filter = try writer { "HAVING can only use grouped columns and aggregates: \($0) isn't grouped." }.filter(having)
            if !filter.clauses.isEmpty { stages.append(["$match": .document(filter.document)]) }
        }
        if select.isDistinct {
            stages.append(try groupedProjection(selectWriter, computed: []))
            stages += try distinctOverResults()
            return stages
        }
        let orderWriter = writer { "ORDER BY can only use grouped columns and aggregates here: \($0) isn't grouped." }
        var sets = BSONDocument()
        var computed: Set<Int> = []
        var sort = BSONDocument()
        var hiddenCount = 0
        for ordering in orderings {
            let key: String
            if let path = orderWriter.queryKey(ordering.expression) {
                key = path
            } else if let index = ordering.column, columns[index].name != "_id", !columns[index].name.contains(".") {
                key = columns[index].name
                if !computed.contains(index) {
                    sets.append(key, try selectWriter.value(columns[index].expression))
                    computed.insert(index)
                }
            } else {
                hiddenCount += 1
                key = Self.unique("_sort\(hiddenCount)", avoiding: taken.union(columns.map(\.name)))
                sets.append(key, try orderWriter.value(ordering.expression))
            }
            if sort[key] == nil { sort.append(key, .int32(ordering.isDescending ? -1 : 1)) }
        }
        if !sets.isEmpty { stages.append(["$set": .document(sets)]) }
        if !sort.isEmpty { stages.append(["$sort": .document(sort)]) }
        stages += windowStages()
        stages.append(try groupedProjection(selectWriter, computed: computed))
        return stages
    }

    /// `$project` of a grouping's columns: keys from `_id`, aggregates by their fields. Each is a value worked out (none
    /// is a field included as it is), so the results' fields are in the select list's order.
    private func groupedProjection(_ writer: SQLExpressionWriter, computed: Set<Int>) throws(SQLError) -> BSONDocument {
        var project = BSONDocument()
        if !columns.contains(where: { $0.name == "_id" }) { project.append("_id", .int32(0)) }
        for (index, column) in columns.enumerated() {
            if computed.contains(index) {
                project.append(column.name, .string("$" + column.name))
                continue
            }
            project.append(column.name, Self.projected(try writer.value(column.expression)))
        }
        return ["$project": .document(project)]
    }

    /// An aggregate's accumulator, its value after the group from its field, and its value for no documents.
    private func accumulate(_ call: SQLFunctionCall) throws(SQLError) -> (BSONValue, (String) -> BSONValue, BSONValue) {
        let plain: (String) -> BSONValue = { .string("$" + $0) }
        if call.isStar { return (.document(["$sum": .int32(1)]), plain, .int32(0)) }
        let argument = call.arguments[0]
        let value = try documents.value(argument)
        let present: BSONValue = argument.isNonNullLiteral ? value
            : .document(["$cond": .array([SQLExpressionWriter.isNotNull(value), value, .string("$$REMOVE")])])
        if call.isDistinct, call.name != "MIN", call.name != "MAX" {
            let after: (String) -> BSONValue
            switch call.name {
            case "COUNT": after = { .document(["$size": .string("$" + $0)]) }
            case "SUM": after = { .document(["$sum": .string("$" + $0)]) }
            default: after = { .document(["$avg": .string("$" + $0)]) }
            }
            return (.document(["$addToSet": present]), after, .array([]))
        }
        switch call.name {
        case "COUNT":
            let counted: BSONValue = argument.isNonNullLiteral ? .int32(1)
                : .document(["$cond": .array([SQLExpressionWriter.isNotNull(value), .int32(1), .int32(0)])])
            return (.document(["$sum": counted]), plain, .int32(0))
        case "SUM": return (.document(["$sum": value]), plain, .int32(0))
        case "AVG": return (.document(["$avg": value]), plain, .null)
        case "MIN": return (.document(["$min": value]), plain, .null)
        default: return (.document(["$max": value]), plain, .null)
        }
    }

    /// `count`, `sum_total`, `count_distinct_email`: an aggregate's field when no column names it.
    private func aggregateName(_ call: SQLFunctionCall, range: NSRange) -> String {
        guard !call.isStar, let argument = call.arguments.first else { return "count" }
        let name = Self.identifier(source.normalizedText(of: argument.range))
        return call.name.lowercased() + (call.isDistinct ? "_distinct" : "") + (name.isEmpty ? "" : "_" + name)
    }

    // MARK: DISTINCT

    /// DISTINCT without grouping: a `$group` on the selected values, sorted and cut, then each back under its name.
    /// With `*`, on the whole results.
    private func distinctStages() throws(SQLError) -> [BSONDocument] {
        if items.contains(where: { if case .column = $0 { return false } else { return true } }) {
            var stages = try projectionStages(computed: [], hidden: [])
            stages.append(["$group": .document(["_id": .string("$$ROOT")])])
            stages.append(["$replaceWith": .string("$_id")])
            var sort = BSONDocument()
            for ordering in orderings {
                guard case .field(let field) = ordering.expression.kind, field.isPlainPath else {
                    throw source.error("With DISTINCT *, ORDER BY can only use fields.", at: ordering.range)
                }
                let key = scope.prefix(of: field.source) + field.dotted
                if sort[key] == nil { sort.append(key, .int32(ordering.isDescending ? -1 : 1)) }
            }
            if !sort.isEmpty { stages.append(["$sort": .document(sort)]) }
            return stages + windowStages()
        }
        return try distinct(values: columns.map { column throws(SQLError) in try documents.value(column.expression) })
    }

    /// DISTINCT over a grouping's results, by their columns' names.
    private func distinctOverResults() throws(SQLError) -> [BSONDocument] {
        try distinct(values: columns.map { .string("$" + $0.name) })
    }

    private func distinct(values: [BSONValue]) throws(SQLError) -> [BSONDocument] {
        var keyNames: [String] = []
        for column in columns { keyNames.append(Self.unique(Self.fieldName(column.name), avoiding: Set(keyNames))) }
        let id: BSONValue
        if values.count == 1 {
            id = values[0]
        } else {
            var fields = BSONDocument()
            for (name, value) in zip(keyNames, values) { fields.append(name, .document(["$ifNull": .array([value, .null])])) }
            id = .document(fields)
        }
        let paths = values.count == 1 ? ["_id"] : keyNames.map { "_id." + $0 }
        var stages: [BSONDocument] = [["$group": .document(["_id": id])]]
        var sort = BSONDocument()
        for ordering in orderings {
            let index = ordering.column ?? columns.firstIndex { column in
                if case .field(let field) = ordering.expression.kind { return column.isField && column.name == scope.prefix(of: field.source) + field.dotted }
                return false
            }
            guard let index else {
                throw source.error("With DISTINCT, ORDER BY can only use selected columns: \(source.text(of: ordering.range)) isn't selected.",
                                   at: ordering.range)
            }
            if sort[paths[index]] == nil { sort.append(paths[index], .int32(ordering.isDescending ? -1 : 1)) }
        }
        if !sort.isEmpty { stages.append(["$sort": .document(sort)]) }
        stages += windowStages()
        var project = BSONDocument()
        if !columns.contains(where: { $0.name == "_id" }) { project.append("_id", .int32(0)) }
        for (column, path) in zip(columns, paths) {
            project.append(column.name, .string("$" + path))
        }
        stages.append(["$project": .document(project)])
        return stages
    }

    // MARK: Names

    /// SQL text as a field's name: each `.` made `_`, a leading `$` made `_`.
    static func fieldName(_ text: String) -> String {
        var name = text.replacingOccurrences(of: ".", with: "_").replacingOccurrences(of: "\u{0}", with: "")
        if name.hasPrefix("$") { name = "_" + name.dropFirst() }
        return name.isEmpty ? "column" : name
    }

    /// Letters, digits and `_`, with every other run made one `_`: `price * qty` is `price_qty`.
    static func identifier(_ text: String) -> String {
        var result = ""
        var pendingUnderscore = false
        for scalar in text.unicodeScalars {
            if scalar.isASCII, scalar.properties.isAlphabetic || ("0"..."9").contains(scalar) || scalar == "_" {
                if pendingUnderscore, !result.isEmpty { result += "_" }
                pendingUnderscore = false
                result.unicodeScalars.append(scalar)
            } else if !scalar.isASCII, scalar.properties.isAlphabetic {
                if pendingUnderscore, !result.isEmpty { result += "_" }
                pendingUnderscore = false
                result.unicodeScalars.append(scalar)
            } else {
                pendingUnderscore = true
            }
        }
        return result
    }

    /// The name, or with `_2`, `_3`… after it until it's not taken.
    static func unique(_ name: String, avoiding taken: Set<String>) -> String {
        guard taken.contains(name) else { return name }
        var number = 2
        while taken.contains("\(name)_\(number)") { number += 1 }
        return "\(name)_\(number)"
    }
}

// swiftlint:enable file_length type_body_length
