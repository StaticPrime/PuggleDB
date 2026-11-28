/// A query filter being built: conditions that must all hold. They're written as one document when their fields allow
/// (`x > 1 AND x < 10` is `{ x: { $gt: 1, $lt: 10 } }`, and `y = 2 AND y > 0` is `{ y: { $eq: 2, $gt: 0 } }`), and as
/// `$and` of each when two conditions on one field can't share it. Aggregation expressions go together in one `$expr`,
/// after the field conditions.
struct SQLFilter: Sendable {
    enum Clause: Sendable {
        /// A field's condition: a value it equals, or a document of query operators.
        case field(String, BSONValue)
        /// An aggregation expression that must be true, which goes in `$expr`.
        case expression(BSONValue)
        /// Filters of which one must hold.
        case or([SQLFilter])
        /// A query document as written.
        case document(BSONDocument)
    }

    var clauses: [Clause] = []

    init(_ clauses: [Clause] = []) {
        self.clauses = clauses
    }

    /// Both filters' conditions.
    static func + (lhs: SQLFilter, rhs: SQLFilter) -> SQLFilter {
        SQLFilter(lhs.clauses + rhs.clauses)
    }

    /// The filter as a query document.
    var document: BSONDocument {
        if let merged { return merged }
        var parts: [BSONValue] = []
        for clause in clauses {
            switch clause {
            case .field(let key, let value): parts.append(.document([key: value]))
            case .expression(let expression): parts.append(.document(["$expr": expression]))
            case .or(let filters): parts.append(.document(["$or": .array(filters.map { .document($0.document) })]))
            case .document(let document): parts.append(.document(document))
            }
        }
        return ["$and": .array(parts)]
    }

    /// One document holding every condition, or nil when two can't share a key.
    private var merged: BSONDocument? {
        var document = BSONDocument()
        var expressions: [BSONValue] = []
        func merge(_ key: String, _ value: BSONValue) -> Bool {
            guard let existing = document[key] else {
                document.append(key, value)
                return true
            }
            guard !key.hasPrefix("$"), let old = Self.operators(existing), let new = Self.operators(value),
                  Set(old.keys).isDisjoint(with: new.keys) else { return false }
            document[key] = .document(BSONDocument(elements: old.elements + new.elements))
            return true
        }
        for clause in clauses {
            switch clause {
            case .field(let key, let value):
                guard merge(key, value) else { return nil }
            case .expression(let expression):
                expressions.append(expression)
            case .or(let filters):
                guard merge("$or", .array(filters.map { .document($0.document) })) else { return nil }
            case .document(let written):
                for element in written {
                    if element.key == "$expr" {
                        expressions.append(element.value)
                    } else {
                        guard merge(element.key, element.value) else { return nil }
                    }
                }
            }
        }
        if expressions.count == 1 {
            document.append("$expr", expressions[0])
        } else if !expressions.isEmpty {
            // One $and of every part, rather than an $and of $ands.
            let parts = expressions.flatMap { expression -> [BSONValue] in
                if case .document(let inner) = expression, inner.count == 1, case .array(let parts)? = inner["$and"] { return parts }
                return [expression]
            }
            document.append("$expr", .document(["$and": .array(parts)]))
        }
        return document
    }

    /// A field's condition as query operators, to share the field with another: an operator document as it is, a value
    /// to equal as `$eq`. A regular expression matches rather than equals, so it can't be one.
    private static func operators(_ condition: BSONValue) -> BSONDocument? {
        switch condition {
        case .document(let document) where isOperatorDocument(document): document
        case .regex: nil
        default: ["$eq": condition]
        }
    }

    /// `{ $gt: 1 }`: every key an operator.
    static func isOperatorDocument(_ document: BSONDocument) -> Bool {
        !document.isEmpty && document.keys.allSatisfy { $0.hasPrefix("$") }
    }
}
