import Foundation

// MARK: Problems

/// Something the builder found while it was edited.
public struct RedisQueryBuilderProblem: Hashable, Sendable {
    /// How much a problem matters.
    public enum Severity: String, Hashable, Sendable {
        /// The server would refuse the command, or it can’t mean what was meant.
        case error
        /// It runs, but probably not as meant.
        case warning
        /// Worth knowing: a clause left out until it’s complete, a dialect raised.
        case note
    }

    /// How much it matters.
    public var severity: Severity
    /// The clause, group, step or reducer it’s about; nil for the search as a whole.
    public var itemID: UUID?
    /// What it is, as a sentence with advice.
    public var message: String

    public init(severity: Severity, itemID: UUID? = nil, message: String) {
        self.severity = severity
        self.itemID = itemID
        self.message = message
    }
}

extension RedisQueryBuilder {
    /// What’s wrong or worth knowing, as it’s edited. With the index’s `fields` it also checks clauses against the
    /// schema: fields that aren’t there or have another type, missing and empty values on fields that don’t index
    /// them, sorting on fields that aren’t sortable, and vectors of the wrong size.
    public func problems(fields: [RedisQueryBuilderField]? = nil) -> [RedisQueryBuilderProblem] {
        var problems: [RedisQueryBuilderProblem] = []
        let byName = Dictionary((fields ?? []).map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        func add(_ severity: RedisQueryBuilderProblem.Severity, _ id: UUID?, _ message: String) {
            problems.append(RedisQueryBuilderProblem(severity: severity, itemID: id, message: message))
        }
        if index.isEmpty { add(.error, nil, "Choose the index to search.") }

        // The clause tree.
        func check(_ group: RedisQueryBuilderGroup, isRoot: Bool) {
            guard group.isEnabled else { return }
            if group.isNegated && group.isOptional { add(.warning, group.id, "A group can’t be both excluded and optional; it’s written as excluded.") }
            if group.isNegated && group.weight != nil { add(.warning, group.id, "An excluded group adds nothing to the score, so its weight is left out.") }
            if let weight = group.weight, weight <= 0 { add(.error, group.id, "A weight must be more than 0.") }
            if !isRoot && group.items.filter(\.isEnabled).isEmpty { add(.note, group.id, "The group is empty, so it’s left out.") }
            for item in group.items where item.isEnabled {
                switch item {
                case .clause(let clause): checkClause(clause)
                case .group(let inner): check(inner, isRoot: false)
                }
            }
        }

        func checkVector(_ vector: RedisQueryBuilderVector, field: RedisQueryBuilderField?, id: UUID) {
            guard let bytes = vector.bytes else {
                add(.note, id, "Give the vector to search with: paste its numbers, paste a blob, or take it from a document.")
                return
            }
            let expectedType = field?.vector?.dataType ?? vector.dataType
            let dimensions = field?.vector?.dimensions ?? vector.dimensions
            if case .numbers(let numbers) = vector.source, let dimensions, numbers.count != dimensions {
                add(.error, id, "The vector has \(numbers.count) numbers; the field’s vectors have \(dimensions).")
            } else if let dimensions, bytes.count != dimensions * expectedType.byteCount {
                add(.error, id, "The vector is \(bytes.count) bytes; the field expects \(dimensions * expectedType.byteCount) (\(dimensions) × \(expectedType.rawValue)).")
            }
            if let fieldType = field?.vector?.dataType, fieldType != vector.dataType, case .numbers = vector.source {
                add(.warning, id, "The numbers are encoded as \(vector.dataType.rawValue), but the field stores \(fieldType.rawValue).")
            }
        }

        func checkClause(_ clause: RedisQueryBuilderClause) {
            let id = clause.id
            let label = clause.field.map { "@\($0)" } ?? "The text"
            if clause.isNegated && clause.isOptional { add(.warning, id, "\(label) can’t be both excluded and optional; it’s written as excluded.") }
            if clause.isNegated && clause.weight != nil { add(.warning, id, "An excluded clause adds nothing to the score, so its weight is left out.") }
            if let weight = clause.weight, weight <= 0 { add(.error, id, "A weight must be more than 0.") }
            var field: RedisQueryBuilderField?
            if let name = clause.field {
                if name.isEmpty {
                    add(.note, id, "Choose a field for the clause.")
                } else if fields != nil {
                    field = byName[name]
                    if field == nil { add(.error, id, "The index has no field named “\(name)”.") }
                }
            } else if case .text = clause.condition {
            } else {
                add(.note, id, "Choose a field for the clause.")
            }
            if let field, let type = clause.condition.fieldType, type != field.type {
                add(.error, id, "@\(field.name) is a \(field.type.rawValue) field, but the clause is written for \(type.rawValue).")
            }
            switch clause.condition {
            case .text(let match):
                let text = match.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if text.isEmpty {
                    add(.note, id, "\(label) has no text yet, so it’s left out.")
                } else if match.mode == .prefix, text.count < 2 {
                    add(.error, id, "A prefix needs at least 2 characters.")
                } else if match.mode == .suffix || match.mode == .contains, text.count < 2 {
                    add(.error, id, "Ends-with and contains need at least 2 characters.")
                } else if match.mode == .fuzzy, !(1...3).contains(match.fuzziness) {
                    add(.warning, id, "Fuzzy matches allow 1 to 3 edits; it’s written as \(max(1, min(3, match.fuzziness))).")
                } else if match.mode == .phrase, match.words.count < 2 {
                    add(.note, id, "A phrase of one word matches like the word alone.")
                }
            case .tag(let match):
                if match.nonEmptyValues.isEmpty { add(.note, id, "\(label) has no values yet, so it’s left out.") }
                if let field, !field.isCaseSensitive, match.nonEmptyValues.contains(where: { $0 != $0.lowercased() }) {
                    add(.note, id, "@\(field.name) isn’t case-sensitive, so capitals in its values don’t matter.")
                }
            case .numeric(let range):
                if let minimum = range.minimum, let maximum = range.maximum,
                   minimum > maximum || (minimum == maximum && (range.excludesMinimum || range.excludesMaximum)) {
                    add(.warning, id, "\(label)’s range is empty, so nothing matches.")
                }
                if range.minimum?.isNaN == true || range.maximum?.isNaN == true { add(.error, id, "A range’s ends must be numbers.") }
            case .geo(let radius):
                if radius.longitude == nil || radius.latitude == nil || radius.radius == nil {
                    add(.note, id, "\(label) needs a longitude, a latitude and a radius; it’s left out until it has them.")
                }
                if let longitude = radius.longitude, abs(longitude) > 180 { add(.error, id, "A longitude must be between −180 and 180.") }
                if let latitude = radius.latitude, abs(latitude) > 85.05112878 { add(.error, id, "A latitude must be between −85.05 and 85.05.") }
                if let distance = radius.radius, distance <= 0 { add(.error, id, "The radius must be more than 0.") }
            case .geoShape(let shape):
                let wkt = shape.wkt.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                if wkt.isEmpty {
                    add(.note, id, "\(label) needs a shape written as WKT, such as POLYGON((0 0, 0 1, 1 1, 0 0)).")
                } else if !wkt.hasPrefix("POINT") && !wkt.hasPrefix("POLYGON") {
                    add(.warning, id, "Shapes are written as POINT(x y) or POLYGON((x y, …)).")
                }
            case .vectorRange(let range):
                if range.radius == nil { add(.note, id, "\(label) needs a distance radius.") }
                if let radius = range.radius, radius < 0 { add(.error, id, "The radius can’t be negative.") }
                if range.epsilon != nil, let algorithm = field?.vector?.algorithm, algorithm == .flat {
                    add(.error, id, "EPSILON only applies to HNSW and SVS-VAMANA fields; @\(field?.name ?? "") is FLAT.")
                }
                checkVector(range.vector, field: field, id: id)
            case .missing:
                if let field, !field.indexesMissing {
                    add(.error, id, "@\(field.name) wasn’t made with INDEXMISSING, so the server can’t find documents without it.")
                }
            case .empty(let type):
                if type != .text && type != .tag { add(.error, id, "Only TEXT and TAG fields can be searched for empty values.") }
                if let field, !field.indexesEmpty {
                    add(.error, id, "@\(field.name) wasn’t made with INDEXEMPTY, so the server can’t find empty values in it.")
                }
            }
        }

        check(root, isRoot: true)

        if let search = vectorSearch, search.isEnabled {
            var field: RedisQueryBuilderField?
            if fields != nil {
                field = byName[search.field]
                if field == nil {
                    add(.error, nil, "The index has no field named “\(search.field)” for the vector search.")
                } else if field?.type != .vector {
                    add(.error, nil, "@\(search.field) isn’t a VECTOR field.")
                }
            }
            if search.k < 1 { add(.error, nil, "The vector search needs at least 1 neighbor (K).") }
            if search.efRuntime != nil, let algorithm = field?.vector?.algorithm, algorithm != .hnsw {
                add(.error, nil, "EF_RUNTIME only applies to HNSW fields.")
            }
            checkVector(search.vector, field: field, id: root.id)
        }

        let chosenDialect = mode == .search ? options.dialect : aggregateOptions.dialect
        if writeQuery().needsDialect2 && chosenDialect < 2 {
            add(.note, nil, "The query needs DIALECT 2 (for vectors, shapes, patterns, missing or empty values), so it’s written with it.")
        }

        switch mode {
        case .search: checkSearchOptions(fields: fields, byName: byName, add: add)
        case .aggregate: checkPipeline(fields: fields, add: add)
        }
        return problems
    }

    private func checkSearchOptions(fields: [RedisQueryBuilderField]?, byName: [String: RedisQueryBuilderField],
                                    add: (RedisQueryBuilderProblem.Severity, UUID?, String) -> Void) {
        if let sort = options.sortBy, !sort.field.isEmpty, fields != nil {
            let isDistance = vectorSearch.map { $0.isEnabled && $0.scoreName == sort.field } ?? false
            if !isDistance {
                if let field = byName[sort.field] {
                    if !field.isSortable { add(.warning, nil, "@\(field.name) isn’t SORTABLE, so sorting by it is slower.") }
                } else {
                    add(.error, nil, "The index has no field named “\(sort.field)” to sort by.")
                }
            }
        }
        if options.limit < 0 || options.offset < 0 { add(.error, nil, "LIMIT’s offset and count can’t be negative.") }
        if options.noContent && !options.returnFields.isEmpty { add(.note, nil, "With NOCONTENT, only keys come back, so RETURN is left out.") }
        if let search = vectorSearch, search.isEnabled, !options.returnFields.isEmpty, !options.noContent,
           !options.returnFields.contains(where: { $0.field == search.scoreName }) {
            add(.note, nil, "Add \(search.scoreName) to RETURN to see each document’s distance.")
        }
        if let highlight = options.highlight, let fields {
            for name in highlight.fields where !fields.contains(where: { $0.name == name && $0.type == .text }) {
                add(.warning, nil, "Only TEXT fields can be highlighted; “\(name)” isn’t one.")
            }
        }
        if let summarize = options.summarize, let fields {
            for name in summarize.fields where !fields.contains(where: { $0.name == name && $0.type == .text }) {
                add(.warning, nil, "Only TEXT fields can be summarized; “\(name)” isn’t one.")
            }
        }
        if (options.highlight?.openTag == nil) != (options.highlight?.closeTag == nil) {
            add(.warning, nil, "Highlighting needs both an opening and a closing tag; the default tags are used.")
        }
        if let timeout = options.timeout, timeout < 0 { add(.error, nil, "TIMEOUT can’t be negative.") }
    }

    private func checkPipeline(fields: [RedisQueryBuilderField]?, add: (RedisQueryBuilderProblem.Severity, UUID?, String) -> Void) {
        var grouped = false
        var limited = false
        for (index, step) in pipeline.enumerated() where step.isEnabled {
            let available = Set(properties(beforeStep: index, fields: fields ?? []))
            func referenced(_ name: String, id: UUID) {
                guard grouped, !name.isEmpty, !name.hasPrefix("$"), !available.contains(name) else { return }
                add(.warning, id, "@\(name) isn’t there after the GROUPBY: only its properties and its reducers’ names are.")
            }
            switch step.operation {
            case .load(let load):
                if grouped { add(.error, step.id, "LOAD can’t come after a GROUPBY; move it before.") }
                if !load.all && load.fields.allSatisfy({ $0.property.isEmpty }) { add(.note, step.id, "Choose the fields to load.") }
            case .groupBy(let group):
                for property in group.properties { referenced(property, id: step.id) }
                for reducer in group.reducers {
                    if reducer.function.takesProperty && (reducer.property ?? "").isEmpty {
                        add(.note, reducer.id, "Choose the property \(reducer.function.rawValue) reads.")
                    } else if let property = reducer.property {
                        referenced(property, id: reducer.id)
                    }
                    if reducer.function == .quantile {
                        if let quantile = reducer.quantile {
                            if quantile < 0 || quantile > 1 { add(.error, reducer.id, "QUANTILE needs a share between 0 and 1.") }
                        } else {
                            add(.note, reducer.id, "QUANTILE needs a share between 0 and 1 (0.5 is the median).")
                        }
                    }
                    if reducer.function == .randomSample {
                        if let size = reducer.sampleSize {
                            if size < 1 { add(.error, reducer.id, "RANDOM_SAMPLE needs a size of at least 1.") }
                        } else {
                            add(.note, reducer.id, "RANDOM_SAMPLE needs a sample size.")
                        }
                    }
                    if reducer.alias == nil || reducer.alias?.isEmpty == true {
                        add(.note, reducer.id, "Name the result with AS, so later steps can use it.")
                    }
                }
                grouped = true
            case .apply(let apply):
                if apply.expression.trimmingCharacters(in: .whitespaces).isEmpty { add(.note, step.id, "Write the expression to apply.") }
                if apply.alias.isEmpty { add(.error, step.id, "APPLY needs a name for its result (AS).") }
            case .filter(let expression):
                if expression.trimmingCharacters(in: .whitespaces).isEmpty { add(.note, step.id, "Write the expression to filter by.") }
            case .sortBy(let sort):
                if sort.keys.allSatisfy({ $0.property.isEmpty }) { add(.note, step.id, "Choose what to sort by.") }
                for key in sort.keys { referenced(key.property, id: step.id) }
                if sort.max == nil, !limited, !pipeline[(index + 1)...].contains(where: { if case .limit = $0.operation { $0.isEnabled } else { false } }) {
                    add(.note, step.id, "Without MAX (or a LIMIT), only the first 10 sorted rows come back.")
                }
                if let max = sort.max, max < 1 { add(.error, step.id, "MAX must be at least 1.") }
            case .limit(let offset, let count):
                limited = true
                if offset < 0 || count < 0 { add(.error, step.id, "LIMIT’s offset and count can’t be negative.") }
            }
        }
        if let cursor = aggregateOptions.cursor {
            if let count = cursor.count, count < 1 { add(.error, nil, "WITHCURSOR’s COUNT must be at least 1.") }
            if let maxIdle = cursor.maxIdle, maxIdle < 1 { add(.error, nil, "WITHCURSOR’s MAXIDLE must be at least 1 millisecond.") }
        }
    }
}
