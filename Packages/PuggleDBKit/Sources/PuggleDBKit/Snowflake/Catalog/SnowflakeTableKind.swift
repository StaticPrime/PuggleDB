import Foundation

/// The kinds of Snowflake table, as a table's details carry them (`properties["Kind"]`): what SHOW TABLES says of it
/// (its `kind` and its `is_dynamic`, `is_external`, `is_iceberg`, `is_hybrid` and `is_event` flags).
enum SnowflakeTableKind: String, CaseIterable, Sendable {
    case permanent = "Permanent"
    case transient = "Transient"
    case temporary = "Temporary"
    case dynamic = "Dynamic"
    case external = "External"
    case iceberg = "Iceberg"
    case hybrid = "Hybrid"
    case event = "Event"

    /// The details property that holds it.
    static let property = "Kind"

    /// A table's kind from its details; a permanent table when they don't say.
    init(_ details: RelationalTableDetails) {
        self = details.properties[Self.property].flatMap(Self.init(rawValue:)) ?? (details.object.kind == .externalTable ? .external : .permanent)
    }

    /// The kind SHOW TABLES' row describes: its `kind` column (TABLE, TRANSIENT, TEMPORARY, LOCAL TEMPORARY…) and its
    /// flags (`Y`, `N`, `true`, `false`).
    init(kind: String?, flags: [String: String?]) {
        func flag(_ name: String) -> Bool {
            guard let value = flags[name] ?? nil else { return false }
            return ["Y", "YES", "TRUE"].contains(value.uppercased())
        }
        if flag("is_dynamic") {
            self = .dynamic
        } else if flag("is_external") {
            self = .external
        } else if flag("is_iceberg") {
            self = .iceberg
        } else if flag("is_hybrid") {
            self = .hybrid
        } else if flag("is_event") {
            self = .event
        } else {
            let word = (kind ?? "").uppercased()
            self = word.contains("TRANSIENT") ? .transient : word.contains("TEMPORARY") ? .temporary : .permanent
        }
    }

    /// The words CREATE writes before TABLE for it: "TRANSIENT ", "TEMPORARY ", "HYBRID ", "DYNAMIC ", "EXTERNAL ",
    /// "ICEBERG ", "EVENT " or "".
    var createWords: String {
        switch self {
        case .permanent: ""
        case .transient: "TRANSIENT "
        case .temporary: "TEMPORARY "
        case .dynamic: "DYNAMIC "
        case .external: "EXTERNAL "
        case .iceberg: "ICEBERG "
        case .hybrid: "HYBRID "
        case .event: "EVENT "
        }
    }

    /// The word DROP and ALTER write before TABLE for it ("DYNAMIC ", "EXTERNAL ", "ICEBERG ", "HYBRID " or "").
    var alterWords: String {
        switch self {
        case .dynamic, .external, .iceberg: createWords
        default: ""
        }
    }

    /// Why its rows can't be changed from a table tab; nil when they can.
    func editingRefusal(_ name: String) -> String? {
        switch self {
        case .dynamic: "“\(name)” is a dynamic table: Snowflake fills it from its query, so its rows can’t be changed here. Change the tables it reads instead."
        case .external: "“\(name)” is an external table, whose rows are files in a stage, so they can’t be changed from here."
        case .event: "“\(name)” is an event table: Snowflake writes its rows as your code logs, so they can’t be changed here."
        default: nil
        }
    }
}
