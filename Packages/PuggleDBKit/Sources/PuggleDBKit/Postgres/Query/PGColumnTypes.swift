import Foundation

/// A table's columns' types by name, each name told apart scalar by scalar, as PostgreSQL tells column names apart:
/// two columns whose names differ only in how an accent is written (`é`, or `e` and U+0301) keep a type each, where a
/// dictionary keyed by `String` keeps one type for both. Written as a dictionary literal (`["id": integer]`) and looked
/// up by a name as written; `RelationalColumnTypes` is the same for the shared builder's types.
public struct PGColumnTypes: Hashable, Sendable, ExpressibleByDictionaryLiteral {
    private var byName: [ScalarName: PGType] = [:]

    public init() {}

    /// Each column's type by its name; of two columns with one name, scalar by scalar, the first's.
    public init<Columns: Sequence>(_ columns: Columns) where Columns.Element == (String, PGType) {
        for (name, type) in columns where byName[ScalarName(name)] == nil {
            byName[ScalarName(name)] = type
        }
    }

    /// Types kept by `String`, where two names Swift takes for one were one already.
    public init(_ types: [String: PGType]) {
        self.init(types.map { ($0.key, $0.value) })
    }

    public init(dictionaryLiteral elements: (String, PGType)...) {
        self.init(elements)
    }

    /// The type of the column named `name`, scalar by scalar.
    public subscript(name: String) -> PGType? {
        get { byName[ScalarName(name)] }
        set { byName[ScalarName(name)] = newValue }
    }

    public var isEmpty: Bool { byName.isEmpty }

    /// Each column's name and type, in no particular order.
    public var columns: [(name: String, type: PGType)] {
        byName.map { (name: $0.key.text, type: $0.value) }
    }

    /// The types as the shared builder knows them, still told apart scalar by scalar.
    public var relational: RelationalColumnTypes {
        RelationalColumnTypes(columns.map { ($0.name, $0.type.relational) })
    }

    /// The shared builder's types read back as PostgreSQL's, told apart the same way.
    public init(relational types: RelationalColumnTypes) {
        self.init(types.columns.map { ($0.name, PGType(relational: $0.type)) })
    }
}
