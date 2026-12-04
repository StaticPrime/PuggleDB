import Foundation

// MARK: A table’s rows

/// What a table tab shows for any SQL database: an object’s rows, filtered by a WHERE clause and sorted by an ORDER BY,
/// both typed as SQL (the filter bar) or made by the visual query builder. The dialect writes its SQL
/// (`RelationalQueryWriting.pageSQL`, `countSQL`, `selectSQL`).
public struct RelationalTableQuery: Hashable, Sendable, Codable {
    public var object: RelationalObjectRef
    /// The condition without the word WHERE ("status = 'shipped' AND total > 100"); empty for every row.
    public var whereClause: String
    /// Without the words ORDER BY ("created_at DESC, id"); empty for the server’s order.
    public var orderBy: String
    /// The columns to show, quoted as the dialect needs; empty for all of them (`*`).
    public var columns: [String]

    public init(object: RelationalObjectRef, whereClause: String = "", orderBy: String = "", columns: [String] = []) {
        self.object = object
        self.whereClause = whereClause
        self.orderBy = orderBy
        self.columns = columns
    }
}

// MARK: The visual query builder

/// The visual query builder for SQL tables: conditions in nested AND/OR groups that write the WHERE clause, sort columns
/// that write the ORDER BY, and columns to show. Reading the filter bar’s text back keeps the rows that didn’t change,
/// so the two follow each other live, as MongoDB’s builder does; whatever it has no condition for is kept as a custom
/// row, as written.
///
/// The builder holds no SQL of its own: a dialect writes and reads it (`RelationalQueryWriting`), and PostgreSQL’s
/// writers carry a `postgres` prefix (`postgresOrderByClause()`) or a PostgreSQL type in their signature.
public struct RelationalQueryBuilder: Hashable, Sendable, Codable {
    public var root: RelationalConditionGroup
    public var sort: [RelationalSortColumn]
    public var columns: [RelationalSelectColumn]
    public var isWhereEnabled: Bool
    public var isSortEnabled: Bool

    public init(root: RelationalConditionGroup = RelationalConditionGroup(), sort: [RelationalSortColumn] = [], columns: [RelationalSelectColumn] = [],
                isWhereEnabled: Bool = true, isSortEnabled: Bool = true) {
        self.root = root
        self.sort = sort
        self.columns = columns
        self.isWhereEnabled = isWhereEnabled
        self.isSortEnabled = isSortEnabled
    }

    /// It has no conditions, sorts or columns.
    public var isEmpty: Bool { root.items.isEmpty && sort.isEmpty && columns.isEmpty }

    /// The group with this ID, anywhere in the builder (the root’s included).
    public func group(_ id: UUID) -> RelationalConditionGroup? {
        root.group(id)
    }

    /// The condition with this ID, anywhere in the builder.
    public func condition(_ id: UUID) -> RelationalCondition? {
        root.condition(id)
    }

    /// The group holding the item with this ID, and the item’s position in it.
    public func location(of id: UUID) -> (group: UUID, index: Int)? {
        root.location(of: id)
    }

    /// Adds a condition to a group (the root by default), at the end or at `index`.
    public mutating func add(_ condition: RelationalCondition, to groupID: UUID? = nil, at index: Int? = nil) {
        insert(.condition(condition), into: groupID, at: index)
    }

    /// Adds an empty group matching `match`, holding `conditions`.
    public mutating func addGroup(_ match: RelationalConditionGroup.Match, to groupID: UUID? = nil, at index: Int? = nil, conditions: [RelationalCondition] = []) {
        insert(.group(RelationalConditionGroup(match: match, items: conditions.map(RelationalConditionItem.condition))), into: groupID, at: index)
    }

    /// Removes the condition or group with this ID, wherever it is.
    public mutating func remove(_ id: UUID) {
        _ = root.removeItem(id)
    }

    /// Moves a condition or group (by drag and drop) into a group, at an index.
    public mutating func move(_ id: UUID, to groupID: UUID, at index: Int) {
        moveItem(id, to: groupID, at: index)
    }

    /// Changes the condition with this ID in place.
    public mutating func updateCondition(_ id: UUID, _ change: (inout RelationalCondition) -> Void) {
        root.updateCondition(id, change)
    }

    /// Changes the group with this ID in place.
    public mutating func updateGroup(_ id: UUID, _ change: (inout RelationalConditionGroup) -> Void) {
        root.updateGroup(id, change)
    }

    /// A column (and a value from a cell, when one was dragged) dropped onto a condition: the condition takes the
    /// column, and the value when it has none yet. A custom row becomes "equals", and so does an operator the column’s
    /// category can’t take (`@>` but for JSON, arrays and ranges; `?` but for JSON; IS TRUE but for booleans).
    public mutating func dropColumn(_ column: String, value: String?, category: RelationalValueCategory?, onto conditionID: UUID) {
        drop(column: column, value: value, category: category, onto: conditionID)
    }

    /// Sorts by a column (dropped on the sort area), replacing an earlier sort on it (moved to `index` when one is
    /// given).
    public mutating func sortBy(_ column: String, ascending: Bool, at index: Int? = nil) {
        sort(by: column, ascending: ascending, at: index)
    }

    /// Changes one sort column in place (its column, direction or NULLs), found by its ID, so two rows on the same
    /// column (or on none yet) are told apart.
    public mutating func updateSort(_ id: UUID, _ change: (inout RelationalSortColumn) -> Void) {
        guard let index = sort.firstIndex(where: { $0.id == id }) else { return }
        change(&sort[index])
    }

    /// Changes one of the columns to show in place, found by its ID.
    public mutating func updateColumn(_ id: UUID, _ change: (inout RelationalSelectColumn) -> Void) {
        guard let index = columns.firstIndex(where: { $0.id == id }) else { return }
        change(&columns[index])
    }

    /// Removes every condition, sort and column, and switches both sections back on.
    public mutating func clear() {
        root = RelationalConditionGroup(id: root.id)
        sort = []
        columns = []
        isWhereEnabled = true
        isSortEnabled = true
    }

    // MARK: SQL through a dialect

    /// The WHERE condition the enabled, complete rows make, as `dialect` writes it ("" for none, or when the section is
    /// switched off). `types` are the columns' types, by name, when known.
    public func whereClause(using dialect: any RelationalQueryWriting, types: [String: RelationalColumnType]) -> String {
        isWhereEnabled ? dialect.whereClause(root, types: types) : ""
    }

    /// The same, with the columns’ types told apart scalar by scalar (`RelationalColumnTypes`).
    public func whereClause(using dialect: any RelationalQueryWriting, types: RelationalColumnTypes) -> String {
        isWhereEnabled ? dialect.whereClause(root, types: types) : ""
    }

    /// The ORDER BY list, as `dialect` writes it ("" for none, or when the section is switched off).
    public func orderByClause(using dialect: any RelationalQueryWriting) -> String {
        isSortEnabled ? dialect.orderByClause(sort) : ""
    }

    /// The table query this builder makes for an object, as `dialect` writes it: its WHERE (typed with `types`), its
    /// ORDER BY and its columns.
    public func tableQuery(for object: RelationalObjectRef, types: [String: RelationalColumnType], using dialect: any RelationalQueryWriting)
        -> RelationalTableQuery {
        RelationalTableQuery(object: object, whereClause: whereClause(using: dialect, types: types), orderBy: orderByClause(using: dialect),
                             columns: dialect.selectList(columns))
    }

    // MARK: Changing the builder

    mutating func insert(_ item: RelationalConditionItem, into groupID: UUID?, at index: Int?) {
        let target = groupID.flatMap { root.group($0) != nil ? $0 : nil } ?? root.id
        root.updateGroup(target) { group in
            let position = min(max(0, index ?? group.items.count), group.items.count)
            group.items.insert(item, at: position)
        }
    }

    mutating func moveItem(_ id: UUID, to groupID: UUID, at index: Int) {
        guard id != root.id, let item = root.item(id) else { return }
        if case .group(let group) = item, group.group(groupID) != nil { return }
        guard root.group(groupID) != nil, let removed = root.removeItem(id) else { return }
        insert(removed, into: groupID, at: index)
    }

    mutating func drop(column: String, value: String?, category: RelationalValueCategory?, onto conditionID: UUID) {
        updateCondition(conditionID) { condition in
            condition.column = column
            if condition.op == .custom {
                condition.op = .equals
                condition.values = []
                condition.valuesAreExpressions = false
            }
            if let category, !RelationalCondition.suits(condition.op, category) { condition.op = .equals }
            guard let value, !condition.values.contains(where: { !$0.isEmpty }) else { return }
            switch condition.op.valueCount {
            case 0: return
            case 2: condition.values = [value, value]
            default: condition.values = [value]
            }
            condition.valuesAreExpressions = false
        }
    }

    /// A sort's column is the name the server gave, so the earlier sort on it is found by its scalars: of two columns
    /// whose names differ only in how an accent is written, sorting by one leaves the sort by the other in.
    mutating func sort(by column: String, ascending: Bool, at index: Int?) {
        if let existing = sort.firstIndex(where: { ScalarName.same($0.column, column) && !$0.isExpression }) {
            var item = sort[existing]
            item.ascending = ascending
            guard let index else {
                sort[existing] = item
                return
            }
            sort.remove(at: existing)
            sort.insert(item, at: min(max(0, index > existing ? index - 1 : index), sort.count))
            return
        }
        sort.insert(RelationalSortColumn(column: column, ascending: ascending), at: min(max(0, index ?? sort.count), sort.count))
    }
}

/// A group of conditions, matching all, any or none of them.
public struct RelationalConditionGroup: Hashable, Sendable, Codable, Identifiable {
    /// How a group’s items combine.
    public enum Match: String, Hashable, Sendable, Codable, CaseIterable {
        /// AND
        case all
        /// OR
        case any
        /// NOT (… OR …)
        case none
    }

    public var id: UUID
    public var match: Match
    public var items: [RelationalConditionItem]
    public var isEnabled: Bool

    public init(id: UUID = UUID(), match: Match = .all, items: [RelationalConditionItem] = [], isEnabled: Bool = true) {
        self.id = id
        self.match = match
        self.items = items
        self.isEnabled = isEnabled
    }
}

/// A condition, or a group of them, in a group.
public enum RelationalConditionItem: Hashable, Sendable, Codable, Identifiable {
    case condition(RelationalCondition)
    case group(RelationalConditionGroup)

    public var id: UUID {
        switch self {
        case .condition(let condition): condition.id
        case .group(let group): group.id
        }
    }

    /// Whether the condition or group is switched on.
    public var isEnabled: Bool {
        switch self {
        case .condition(let condition): condition.isEnabled
        case .group(let group): group.isEnabled
        }
    }

    /// The condition, when it’s one.
    public var condition: RelationalCondition? {
        if case .condition(let condition) = self { condition } else { nil }
    }

    /// The group, when it’s one.
    public var group: RelationalConditionGroup? {
        if case .group(let group) = self { group } else { nil }
    }
}

/// The comparisons a condition makes. The raw values are what saved builders store (PostgreSQL’s operators first had
/// them); each dialect offers the ones it can write (`RelationalQueryWriting.conditionOperators`).
public enum RelationalConditionOperator: String, Hashable, Sendable, Codable, CaseIterable {
    case equals = "="
    case notEquals = "<>"
    case less = "<"
    case lessOrEqual = "<="
    case greater = ">"
    case greaterOrEqual = ">="
    case like = "LIKE"
    case notLike = "NOT LIKE"
    /// LIKE ignoring case (PostgreSQL’s ILIKE).
    case iLike = "ILIKE"
    case notILike = "NOT ILIKE"
    /// Contains, starts with, ends with: LIKE with the value escaped and wrapped in `%`.
    case contains
    case startsWith
    case endsWith
    /// A regular expression match (PostgreSQL’s `~`), and one ignoring case (`~*`).
    case matchesRegex = "~"
    case matchesRegexIgnoringCase = "~*"
    case isIn = "IN"
    case notIn = "NOT IN"
    case between = "BETWEEN"
    case notBetween = "NOT BETWEEN"
    case isNull = "IS NULL"
    case isNotNull = "IS NOT NULL"
    case isTrue = "IS TRUE"
    case isFalse = "IS FALSE"
    /// JSON and arrays: contains this value (PostgreSQL’s `@>`).
    case containsValue = "@>"
    /// JSON: has this key (PostgreSQL’s `?`).
    case hasKey = "?"
    /// Written as typed, from the filter bar: `values[0]` holds the SQL.
    case custom

    /// How many values it takes: 0 (IS NULL), 1, 2 (BETWEEN) or any number (IN).
    public var valueCount: Int? {
        switch self {
        case .isNull, .isNotNull, .isTrue, .isFalse: 0
        case .between, .notBetween: 2
        case .isIn, .notIn: nil
        default: 1
        }
    }
}

/// One condition: a column, an operator and its values (as text; quoted and cast when written out).
public struct RelationalCondition: Hashable, Sendable, Codable, Identifiable {
    public var id: UUID
    public var column: String
    public var op: RelationalConditionOperator
    /// The values as typed: one, two for BETWEEN, any number for IN. For `.custom`, the SQL in `values[0]`.
    public var values: [String]
    /// A value is an expression, written without quotes (`now() - interval '7 days'`), not a literal.
    public var valuesAreExpressions: Bool
    public var isEnabled: Bool

    public init(id: UUID = UUID(), column: String = "", op: RelationalConditionOperator = .equals, values: [String] = [], valuesAreExpressions: Bool = false,
                isEnabled: Bool = true) {
        self.id = id
        self.column = column
        self.op = op
        self.values = values
        self.valuesAreExpressions = valuesAreExpressions
        self.isEnabled = isEnabled
    }

    /// Ready to be written: a column, and as many values as the operator takes (expressions not blank); a custom row
    /// needs only its SQL.
    public var isComplete: Bool {
        isCompleteForWriting
    }

    /// Whether an operator makes sense for a category: `@>` for JSON, arrays and ranges, `?` for JSON, IS TRUE and IS
    /// FALSE for booleans; the rest for any category (text operators compare its text).
    static func suits(_ op: RelationalConditionOperator, _ category: RelationalValueCategory) -> Bool {
        switch op {
        case .containsValue: [.json, .array, .range, .other].contains(category)
        case .hasKey: category == .json || category == .other
        case .isTrue, .isFalse: category == .boolean || category == .other
        default: true
        }
    }

    var isCompleteForWriting: Bool {
        if op == .custom { return values.first.map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false }
        guard !column.isEmpty else { return false }
        let needed = op.valueCount
        switch needed {
        case 0: return true
        case nil: return !values.isEmpty && (!valuesAreExpressions || values.allSatisfy { !$0.trimmingCharacters(in: .whitespaces).isEmpty })
        case let count?:
            guard values.count >= count else { return false }
            return !valuesAreExpressions || values.prefix(count).allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        }
    }
}

/// A column (or expression) to sort by.
public struct RelationalSortColumn: Hashable, Sendable, Codable, Identifiable {
    public var id: UUID
    /// A column’s name, or with `isExpression` the SQL to sort by.
    public var column: String
    public var ascending: Bool
    /// NULLS FIRST / NULLS LAST, nil for the default.
    public var nullsFirst: Bool?
    /// Written as typed, from the filter bar: `column` holds an expression (`lower(name)`, `2`), the way a custom
    /// condition holds its SQL.
    public var isExpression: Bool

    public init(id: UUID = UUID(), column: String, ascending: Bool = true, nullsFirst: Bool? = nil, isExpression: Bool = false) {
        self.id = id
        self.column = column
        self.ascending = ascending
        self.nullsFirst = nullsFirst
        self.isExpression = isExpression
    }

    private enum CodingKeys: String, CodingKey {
        case id, column, ascending, nullsFirst, isExpression
    }

    /// Sorts saved before `isExpression` existed read as columns.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        column = try container.decode(String.self, forKey: .column)
        ascending = try container.decodeIfPresent(Bool.self, forKey: .ascending) ?? true
        nullsFirst = try container.decodeIfPresent(Bool.self, forKey: .nullsFirst)
        isExpression = try container.decodeIfPresent(Bool.self, forKey: .isExpression) ?? false
    }
}

/// A column to show.
public struct RelationalSelectColumn: Hashable, Sendable, Codable, Identifiable {
    public var id: UUID
    public var column: String

    public init(id: UUID = UUID(), column: String) {
        self.id = id
        self.column = column
    }
}

// MARK: Finding and changing items

extension RelationalConditionGroup {
    func group(_ id: UUID) -> RelationalConditionGroup? {
        if self.id == id { return self }
        for case .group(let inner) in items {
            if let found = inner.group(id) { return found }
        }
        return nil
    }

    func condition(_ id: UUID) -> RelationalCondition? {
        for item in items {
            switch item {
            case .condition(let condition) where condition.id == id: return condition
            case .group(let inner): if let found = inner.condition(id) { return found }
            default: break
            }
        }
        return nil
    }

    func item(_ id: UUID) -> RelationalConditionItem? {
        for item in items {
            if item.id == id { return item }
            if case .group(let inner) = item, let found = inner.item(id) { return found }
        }
        return nil
    }

    func location(of id: UUID) -> (group: UUID, index: Int)? {
        for (index, item) in items.enumerated() {
            if item.id == id { return (self.id, index) }
            if case .group(let inner) = item, let found = inner.location(of: id) { return found }
        }
        return nil
    }

    /// Removes an item anywhere inside, and returns it.
    mutating func removeItem(_ id: UUID) -> RelationalConditionItem? {
        if let index = items.firstIndex(where: { $0.id == id }) {
            return items.remove(at: index)
        }
        for index in items.indices {
            guard case .group(var inner) = items[index] else { continue }
            if let removed = inner.removeItem(id) {
                items[index] = .group(inner)
                return removed
            }
        }
        return nil
    }

    mutating func updateGroup(_ id: UUID, _ change: (inout RelationalConditionGroup) -> Void) {
        if self.id == id {
            change(&self)
            return
        }
        for index in items.indices {
            guard case .group(var inner) = items[index], inner.group(id) != nil else { continue }
            inner.updateGroup(id, change)
            items[index] = .group(inner)
            return
        }
    }

    mutating func updateCondition(_ id: UUID, _ change: (inout RelationalCondition) -> Void) {
        for index in items.indices {
            switch items[index] {
            case .condition(var condition) where condition.id == id:
                change(&condition)
                items[index] = .condition(condition)
                return
            case .group(var inner) where inner.condition(id) != nil:
                inner.updateCondition(id, change)
                items[index] = .group(inner)
                return
            default:
                continue
            }
        }
    }
}
