import Foundation

// MARK: Completion for search commands

/// A completion the editor can offer while a search command is typed.
public struct RedisSearchCompletionItem: Hashable, Sendable, Identifiable {
    /// What a completion offers.
    public enum Kind: String, Hashable, Sendable {
        /// An index name.
        case index
        /// A field of the index.
        case field
        /// A function for APPLY and FILTER expressions.
        case function
        /// A reducer for GROUPBY.
        case reducer
    }

    /// What the list shows: `idx:dogs`, `@breed`, `upper`, `COUNT_DISTINCT`.
    public var label: String
    /// What’s inserted.
    public var text: String
    /// The part of `text` to select after inserting, so it can be typed over (`tag` in `@breed:{tag}`), as a range of
    /// characters; nil to put the cursor after the text.
    public var placeholder: Range<Int>?
    /// What it is.
    public var kind: Kind
    /// A short description: a field’s type, a function’s signature.
    public var detail: String?

    public var id: String { kind.rawValue + ":" + label }

    public init(label: String, text: String, placeholder: Range<Int>? = nil, kind: Kind, detail: String? = nil) {
        self.label = label
        self.text = text
        self.placeholder = placeholder
        self.kind = kind
        self.detail = detail
    }
}

/// What the editor’s completion needs for search commands: which argument holds the index, the index names (quoted
/// for a command line), each field with the snippet its type inserts in a query, and the functions APPLY, FILTER and
/// REDUCE take. Index names come from `RedisIndexes.names`, fields from `RedisIndexes.info`.
public enum RedisSearchCompletion {
    /// Where a field is being typed.
    public enum FieldContext: Hashable, Sendable {
        /// Inside a query string: the field with a typed snippet (`@breed:{tag}`).
        case query
        /// Where a property is expected in an aggregation (LOAD, GROUPBY, REDUCE, SORTBY, APPLY): `@breed`.
        case property
        /// Where a field’s bare name goes (RETURN, SORTBY and HIGHLIGHT FIELDS in FT.SEARCH, FT.TAGVALS): `breed`.
        case name
    }

    /// For each command that names an index, the index’s argument position (the command itself is 0).
    public static let indexPositions: [String: Int] = [
        "FT.SEARCH": 1, "FT.AGGREGATE": 1, "FT.EXPLAIN": 1, "FT.EXPLAINCLI": 1, "FT.PROFILE": 1, "FT.HYBRID": 1, "FT.SPELLCHECK": 1,
        "FT.TAGVALS": 1, "FT.ALTER": 1, "FT.INFO": 1, "FT.DROPINDEX": 1, "FT.SYNUPDATE": 1, "FT.SYNDUMP": 1, "FT.CURSOR": 2,
        "FT.ALIASADD": 2, "FT.ALIASUPDATE": 2,
    ]

    /// The commands whose arguments can name the index’s fields, so completion looks the index up.
    public static let commandsWithFields: Set<String> = ["FT.SEARCH", "FT.AGGREGATE", "FT.EXPLAIN", "FT.EXPLAINCLI", "FT.PROFILE", "FT.HYBRID",
                                                         "FT.SPELLCHECK", "FT.TAGVALS", "FT.ALTER"]

    /// The index a command’s arguments name, when it names one and it’s been typed.
    public static func indexName(in arguments: [Data]) -> String? {
        guard let first = arguments.first, let position = indexPositions[String(decoding: first, as: UTF8.self).uppercased()],
              position < arguments.count else { return nil }
        return String(decoding: arguments[position], as: UTF8.self)
    }

    /// The index names to offer, each inserted as a command line reads it (bare when safe, else quoted).
    public static func indexItems(_ names: [String]) -> [RedisSearchCompletionItem] {
        names.map { name in
            RedisSearchCompletionItem(label: name.isEmpty ? "(empty name)" : name, text: RedisSearchSyntax.quoteIndexName(name), kind: .index,
                                      detail: "Index")
        }
    }

    /// The fields to offer, written for where they’re typed.
    public static func fieldItems(_ fields: [RedisIndexField], context: FieldContext) -> [RedisSearchCompletionItem] {
        fields.map { field in
            let detail = field.type.rawValue + (field.isSortable ? ", sortable" : "")
            switch context {
            case .query:
                let snippet = snippet(for: field)
                return RedisSearchCompletionItem(label: "@" + field.name, text: snippet.text, placeholder: snippet.placeholder, kind: .field, detail: detail)
            case .property:
                return RedisSearchCompletionItem(label: "@" + field.name, text: "@" + field.name, kind: .field, detail: detail)
            case .name:
                return RedisSearchCompletionItem(label: field.name, text: field.name, kind: .field, detail: detail)
            }
        }
    }

    /// What picking a field inserts in a query, by its type, and the part to type over: TAG `@f:{tag}`, TEXT
    /// `@f:(term)`, NUMERIC `@f:[min max]`, GEO `@f:[lon lat radius unit]`, GEOSHAPE `@f:[WITHIN $shape]`, VECTOR
    /// `@f $vector` (for inside `[KNN k …]`). The field’s name is escaped as queries need.
    public static func snippet(for field: RedisIndexField) -> (text: String, placeholder: Range<Int>?) {
        let reference = RedisSearchSyntax.fieldReference(field.name)
        let (before, hole, after): (String, String, String)
        switch field.type {
        case .tag: (before, hole, after) = (reference + ":{", "tag", "}")
        case .text: (before, hole, after) = (reference + ":(", "term", ")")
        case .numeric: (before, hole, after) = (reference + ":[", "min max", "]")
        case .geo: (before, hole, after) = (reference + ":[", "lon lat radius unit", "]")
        case .geoShape: (before, hole, after) = (reference + ":[WITHIN ", "$shape", "]")
        case .vector: (before, hole, after) = (reference + " $", "vector", "")
        }
        return (before + hole + after, before.count..<(before.count + hole.count))
    }

    /// The functions APPLY and FILTER expressions take, each inserted with its parentheses and the cursor inside.
    public static func functionItems() -> [RedisSearchCompletionItem] {
        RedisAggregateExpressionFunction.all.map { function in
            let text = function.name + "()"
            return RedisSearchCompletionItem(label: function.name, text: text, placeholder: text.count - 1..<(text.count - 1), kind: .function,
                                             detail: function.signature)
        }
    }

    /// The reducers GROUPBY takes after REDUCE.
    public static func reducerItems() -> [RedisSearchCompletionItem] {
        RedisAggregateFunction.allCases.map { function in
            RedisSearchCompletionItem(label: function.rawValue, text: function.rawValue, kind: .reducer, detail: function.summary)
        }
    }
}
