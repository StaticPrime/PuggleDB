import Foundation

/// A table’s columns’ types by name, each name told apart scalar by scalar, as `RelationalObjectRef` tells names apart:
/// two columns whose names differ only in how an accent is written (`é`, or `e` and U+0301), which PostgreSQL and MySQL
/// keep apart, keep a type each, where a dictionary keyed by `String` keeps one type for both. Written as a dictionary
/// literal (`["id": int]`) and looked up by a name as written.
public struct RelationalColumnTypes: Hashable, Sendable, ExpressibleByDictionaryLiteral {
    private var byName: [ScalarName: RelationalColumnType] = [:]

    public init() {}

    /// Each column’s type by its name; of two columns with one name, scalar by scalar, the first’s.
    public init<Columns: Sequence>(_ columns: Columns) where Columns.Element == (String, RelationalColumnType) {
        for (name, type) in columns where byName[ScalarName(name)] == nil {
            byName[ScalarName(name)] = type
        }
    }

    /// Types kept by `String`, where two names Swift takes for one were one already.
    public init(_ types: [String: RelationalColumnType]) {
        self.init(types.map { ($0.key, $0.value) })
    }

    public init(dictionaryLiteral elements: (String, RelationalColumnType)...) {
        self.init(elements)
    }

    /// The type of the column named `name`, scalar by scalar.
    public subscript(name: String) -> RelationalColumnType? {
        get { byName[ScalarName(name)] }
        set { byName[ScalarName(name)] = newValue }
    }

    public var isEmpty: Bool { byName.isEmpty }

    /// Each column’s name and type, in no particular order.
    public var columns: [(name: String, type: RelationalColumnType)] {
        byName.map { (name: $0.key.text, type: $0.value) }
    }

    /// The types keyed by `String`, for a writer that looks a column up that way: of two names Swift takes for one, one
    /// type.
    public var keyedByText: [String: RelationalColumnType] {
        Dictionary(columns.map { ($0.name, $0.type) }, uniquingKeysWith: { first, _ in first })
    }
}
