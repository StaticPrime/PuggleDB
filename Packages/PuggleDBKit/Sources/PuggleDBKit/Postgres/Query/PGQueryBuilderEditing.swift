import Foundation

// MARK: Changing the builder

extension PGQueryBuilder {
    /// The group holding the item with this ID, and the item's position in it.
    public func location(of id: UUID) -> (group: UUID, index: Int)? {
        root.location(of: id)
    }

    /// The columns to show as `PGTableQuery.columns` takes them: quoted as needed, empty for all.
    public var selectColumns: [String] {
        var seen: Set<String> = []
        return columns.map(\.column).filter { !$0.isEmpty && seen.insert($0).inserted }.map(PostgresSQL.quoteIdentifier)
    }

    /// The table query this builder makes for a relation: its WHERE (typed with `types`), ORDER BY and columns.
    public func tableQuery(for relation: PGRelationRef, types: [String: PGType] = [:]) -> PGTableQuery {
        PGTableQuery(relation: relation, whereClause: whereClause(types: types), orderBy: orderByClause, columns: selectColumns)
    }

    mutating func insert(_ item: PGConditionItem, into groupID: UUID?, at index: Int?) {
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

    mutating func drop(column: String, value: String?, type: PGType?, onto conditionID: UUID) {
        updateCondition(conditionID) { condition in
            condition.column = column
            if condition.op == .custom {
                condition.op = .equals
                condition.values = []
                condition.valuesAreExpressions = false
            }
            if let type, !PGCondition.suits(condition.op, type) { condition.op = .equals }
            guard let value, !condition.values.contains(where: { !$0.isEmpty }) else { return }
            switch condition.op.valueCount {
            case 0: return
            case 2: condition.values = [value, value]
            default: condition.values = [value]
            }
            condition.valuesAreExpressions = false
        }
    }

    mutating func sort(by column: String, ascending: Bool, at index: Int?) {
        if let existing = sort.firstIndex(where: { $0.column == column && !$0.isExpression }) {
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
        sort.insert(PGSortColumn(column: column, ascending: ascending), at: min(max(0, index ?? sort.count), sort.count))
    }
}

extension PGCondition {
    /// Whether an operator makes sense for a type: `@>` for JSON, arrays and ranges, `?` for JSON, IS TRUE and IS
    /// FALSE for booleans; the rest for any type (text operators compare its text).
    static func suits(_ op: PGConditionOperator, _ type: PGType) -> Bool {
        switch op {
        case .containsValue: [.json, .array, .range, .other].contains(type.category)
        case .hasKey: type.category == .json || type.category == .other
        case .isTrue, .isFalse: type.category == .boolean || type.category == .other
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

// MARK: Finding and changing items

extension PGConditionGroup {
    func group(_ id: UUID) -> PGConditionGroup? {
        if self.id == id { return self }
        for case .group(let inner) in items {
            if let found = inner.group(id) { return found }
        }
        return nil
    }

    func condition(_ id: UUID) -> PGCondition? {
        for item in items {
            switch item {
            case .condition(let condition) where condition.id == id: return condition
            case .group(let inner): if let found = inner.condition(id) { return found }
            default: break
            }
        }
        return nil
    }

    func item(_ id: UUID) -> PGConditionItem? {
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
    mutating func removeItem(_ id: UUID) -> PGConditionItem? {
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

    mutating func updateGroup(_ id: UUID, _ change: (inout PGConditionGroup) -> Void) {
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

    mutating func updateCondition(_ id: UUID, _ change: (inout PGCondition) -> Void) {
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

extension PGConditionItem {
    public var isEnabled: Bool {
        switch self {
        case .condition(let condition): condition.isEnabled
        case .group(let group): group.isEnabled
        }
    }

    public var condition: PGCondition? {
        if case .condition(let condition) = self { condition } else { nil }
    }

    public var group: PGConditionGroup? {
        if case .group(let group) = self { group } else { nil }
    }
}
