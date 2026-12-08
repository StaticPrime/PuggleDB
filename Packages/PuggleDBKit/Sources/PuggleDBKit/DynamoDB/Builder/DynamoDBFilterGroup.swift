import Foundation

/// What one row of the builder's filter tests.
public enum DynamoDBFilterOperator: String, Hashable, Sendable, Codable, CaseIterable {
    case equal, notEqual, less, lessOrEqual, greater, greaterOrEqual
    case between
    case `in`
    case beginsWith, notBeginsWith
    case contains, notContains
    case exists, notExists
    case hasType, notHasType
    case sizeEqual, sizeNotEqual, sizeLess, sizeLessOrEqual, sizeGreater, sizeGreaterOrEqual
    /// A condition the builder has no row for, kept exactly as it was written.
    case custom

    /// The operator menu's wording.
    public var title: String {
        switch self {
        case .equal: "equals"
        case .notEqual: "does not equal"
        case .less: "is less than"
        case .lessOrEqual: "is at most"
        case .greater: "is greater than"
        case .greaterOrEqual: "is at least"
        case .between: "is between"
        case .in: "is one of"
        case .beginsWith: "begins with"
        case .notBeginsWith: "does not begin with"
        case .contains: "contains"
        case .notContains: "does not contain"
        case .exists: "exists"
        case .notExists: "does not exist"
        case .hasType: "has type"
        case .notHasType: "does not have type"
        case .sizeEqual: "has size"
        case .sizeNotEqual: "does not have size"
        case .sizeLess: "has size less than"
        case .sizeLessOrEqual: "has size at most"
        case .sizeGreater: "has size greater than"
        case .sizeGreaterOrEqual: "has size at least"
        case .custom: "custom"
        }
    }

    /// A short form for narrow rows: "=", "≠", "<", "between", "size >".
    public var shortTitle: String {
        switch self {
        case .equal: "="
        case .notEqual: "≠"
        case .less: "<"
        case .lessOrEqual: "≤"
        case .greater: ">"
        case .greaterOrEqual: "≥"
        case .sizeEqual: "size ="
        case .sizeNotEqual: "size ≠"
        case .sizeLess: "size <"
        case .sizeLessOrEqual: "size ≤"
        case .sizeGreater: "size >"
        case .sizeGreaterOrEqual: "size ≥"
        default: title
        }
    }

    /// How many values the row takes: none (exists), one, two (between), or a list (is one of). Type tests take a
    /// type, kept as the row's value type.
    public var arity: Arity {
        switch self {
        case .exists, .notExists, .hasType, .notHasType, .custom: .none
        case .between: .range
        case .in: .list
        default: .one
        }
    }

    /// How many values an operator takes.
    public enum Arity: Hashable, Sendable {
        case none, one, range, list
    }

    /// Whether the row compares an attribute's size, a number, rather than the attribute.
    public var comparesSize: Bool { sizeComparator != nil }

    /// Whether the operator tests a type (`attribute_type`).
    public var testsType: Bool { self == .hasType || self == .notHasType }

    /// The comparator of a comparison row.
    public var comparator: DynamoDBComparator? {
        switch self {
        case .equal: .equal
        case .notEqual: .notEqual
        case .less: .less
        case .lessOrEqual: .lessOrEqual
        case .greater: .greater
        case .greaterOrEqual: .greaterOrEqual
        default: nil
        }
    }

    /// The comparator of a size row.
    public var sizeComparator: DynamoDBComparator? {
        switch self {
        case .sizeEqual: .equal
        case .sizeNotEqual: .notEqual
        case .sizeLess: .less
        case .sizeLessOrEqual: .lessOrEqual
        case .sizeGreater: .greater
        case .sizeGreaterOrEqual: .greaterOrEqual
        default: nil
        }
    }

    static func comparison(_ comparator: DynamoDBComparator) -> DynamoDBFilterOperator {
        switch comparator {
        case .equal: .equal
        case .notEqual: .notEqual
        case .less: .less
        case .lessOrEqual: .lessOrEqual
        case .greater: .greater
        case .greaterOrEqual: .greaterOrEqual
        }
    }

    static func size(_ comparator: DynamoDBComparator) -> DynamoDBFilterOperator {
        switch comparator {
        case .equal: .sizeEqual
        case .notEqual: .sizeNotEqual
        case .less: .sizeLess
        case .lessOrEqual: .sizeLessOrEqual
        case .greater: .sizeGreater
        case .greaterOrEqual: .sizeGreaterOrEqual
        }
    }

    /// The operator menu, in sections.
    public static let menuSections: [[DynamoDBFilterOperator]] = [
        [.equal, .notEqual, .less, .lessOrEqual, .greater, .greaterOrEqual, .between, .in],
        [.beginsWith, .notBeginsWith, .contains, .notContains],
        [.exists, .notExists, .hasType, .notHasType],
        [.sizeEqual, .sizeNotEqual, .sizeLess, .sizeLessOrEqual, .sizeGreater, .sizeGreaterOrEqual],
    ]
}

/// One row of the builder's filter: an attribute, what it's tested with, and the values, kept as the text typed with
/// the type they're read as, so a half-typed value stays as it is while it's typed.
public struct DynamoDBFilterCondition: Hashable, Sendable, Identifiable {
    public var id: UUID
    /// The attribute's path as `DynamoDBPathText` writes it: `address.city`, `tags[0]`, `"name.with.dots"`.
    public var path: String
    public var op: DynamoDBFilterOperator
    /// The values as typed: one for most operators, two for "is between" (from, to), one comma-separated list for "is
    /// one of", none for "exists". A size row's value is a number.
    public var values: [String]
    /// The type the values are read as; for a type test, the type tested.
    public var valueType: DynamoDBValueType
    /// For a custom row: the condition as it was.
    public var custom: DynamoDBCondition?
    /// Off leaves the row out of the filter.
    public var isEnabled: Bool

    public init(id: UUID = UUID(), path: String = "", op: DynamoDBFilterOperator = .equal, values: [String] = [""],
                valueType: DynamoDBValueType = .string, isEnabled: Bool = true) {
        self.id = id
        self.path = path
        self.op = op
        self.values = values
        self.valueType = valueType
        self.isEnabled = isEnabled
    }

    /// A custom row holding `condition` exactly.
    public init(id: UUID = UUID(), custom condition: DynamoDBCondition, isEnabled: Bool = true) {
        self.init(id: id, path: "", op: .custom, values: [], valueType: .string, isEnabled: isEnabled)
        custom = condition
    }

    /// A row for an attribute dragged in from the results: "equals" its value, or "exists" for a map, a list, a set or
    /// no value at all, which are rarely compared whole.
    public static func forDropped(path: String, value: DynamoDBValue?) -> DynamoDBFilterCondition {
        guard let value, value.type.isKeyType || value.type == .bool || value.type == .null else {
            return DynamoDBFilterCondition(path: path, op: .exists, values: [])
        }
        if value.type == .null {
            return DynamoDBFilterCondition(path: path, op: .hasType, values: [], valueType: .null)
        }
        return DynamoDBFilterCondition(path: path, op: .equal, values: [DynamoDBValueText.editing(value)], valueType: value.type)
    }

    // MARK: Changing

    /// Switches the operator, keeping what values still fit: the first value for one-value operators, the first two
    /// for "is between", a list for "is one of". A size row's values are numbers.
    public mutating func changeOperator(to newOperator: DynamoDBFilterOperator) {
        guard newOperator != op else { return }
        if newOperator.comparesSize != op.comparesSize, !op.testsType, !newOperator.testsType {
            values = [""]
            valueType = newOperator.comparesSize ? .number : .string
        }
        if newOperator.comparesSize { valueType = .number }
        switch newOperator.arity {
        case .none:
            if newOperator.testsType, !op.testsType { valueType = .string }
            values = []
        case .one, .list:
            values = [values.first ?? ""]
        case .range:
            values = [values.first ?? "", values.count > 1 ? values[1] : ""]
        }
        if op.testsType, !newOperator.testsType, !valueType.isKeyType, valueType != .bool { valueType = .string }
        if newOperator == .beginsWith || newOperator == .notBeginsWith, valueType != .binary { valueType = .string }
        op = newOperator
        custom = nil
    }

    // MARK: The condition

    /// What's wrong with the row, for showing beside it; nil when it's complete or switched off.
    public var problem: String? {
        guard isEnabled, op != .custom else { return nil }
        switch build() {
        case .success: return nil
        case .failure(let error): return error.message
        }
    }

    /// Whether the row makes a condition.
    public var isComplete: Bool {
        if op == .custom { return custom != nil }
        if case .success = build() { return true }
        return false
    }

    /// The row's condition; nil when it isn't complete.
    public var condition: DynamoDBCondition? {
        if op == .custom { return custom }
        return try? build().get()
    }

    /// The row's condition, or why it can't make one.
    public func build() -> Result<DynamoDBCondition, DynamoDBValueError> {
        if op == .custom {
            return custom.map { .success($0) } ?? .failure(DynamoDBValueError("This row has no condition."))
        }
        guard let attributePath = DynamoDBPathText.path(path) else {
            return .failure(DynamoDBValueError(path.trimmingCharacters(in: .whitespaces).isEmpty
                ? "Choose an attribute." : "“\(path)” isn’t an attribute path."))
        }
        let operand = DynamoDBOperand.path(attributePath)
        func value(_ index: Int) -> Result<DynamoDBValue, DynamoDBValueError> {
            DynamoDBValueText.parse(index < values.count ? values[index] : "", as: valueType)
        }
        if let comparator = op.comparator {
            return value(0).map { .comparison(operand, comparator, .value($0)) }
        }
        if let comparator = op.sizeComparator {
            return DynamoDBValueText.number(values.first ?? "").map { .comparison(.size(attributePath), comparator, .value(.number($0))) }
        }
        switch op {
        case .between:
            return value(0).flatMap { low in value(1).map { high in .between(operand, lower: .value(low), upper: .value(high)) } }
        case .in:
            let parts = valueType.isSet || valueType == .map || valueType == .list
                ? [values.first ?? ""] : DynamoDBValueText.splitList(values.first ?? "")
            guard !parts.isEmpty else { return .failure(DynamoDBValueError("Type one or more values, separated by commas.")) }
            guard parts.count <= 100 else { return .failure(DynamoDBValueError("“is one of” takes at most 100 values.")) }
            var list: [DynamoDBOperand] = []
            for part in parts {
                switch DynamoDBValueText.parse(part, as: valueType) {
                case .success(let parsed): list.append(.value(parsed))
                case .failure(let error): return .failure(error)
                }
            }
            return .success(.in(operand, list))
        case .beginsWith, .notBeginsWith:
            return value(0).map { prefix in
                let test = DynamoDBCondition.beginsWith(operand, .value(prefix))
                return op == .beginsWith ? test : .not(test)
            }
        case .contains, .notContains:
            return value(0).map { element in
                let test = DynamoDBCondition.contains(operand, .value(element))
                return op == .contains ? test : .not(test)
            }
        case .exists:
            return .success(.attributeExists(attributePath))
        case .notExists:
            return .success(.attributeNotExists(attributePath))
        case .hasType, .notHasType:
            let test = DynamoDBCondition.attributeType(attributePath, .value(.string(valueType.rawValue)))
            return .success(op == .hasType ? test : .not(test))
        default:
            return .failure(DynamoDBValueError("This row has no condition."))
        }
    }

    // MARK: Reading

    /// The row for a condition, when the builder has a row for it: a path compared with a value, a path's size compared
    /// with a number, a path between two values or one of several (of one type), begins_with, contains,
    /// attribute_exists, attribute_not_exists and attribute_type, and NOT of begins_with, contains and attribute_type.
    /// Nil otherwise.
    public static func reading(_ condition: DynamoDBCondition, id: UUID = UUID()) -> DynamoDBFilterCondition? {
        func row(_ path: DynamoDBAttributePath, _ op: DynamoDBFilterOperator, _ values: [DynamoDBValue]) -> DynamoDBFilterCondition? {
            guard let first = values.first else {
                return DynamoDBFilterCondition(id: id, path: DynamoDBPathText.text(path), op: op, values: [])
            }
            guard values.allSatisfy({ $0.type == first.type }) else { return nil }
            let texts: [String]
            if op == .in {
                guard first.type.isKeyType || first.type == .bool else { return nil }
                texts = [values.map { listText($0) }.joined(separator: ", ")]
            } else {
                texts = values.map(DynamoDBValueText.editing)
            }
            let row = DynamoDBFilterCondition(id: id, path: DynamoDBPathText.text(path), op: op, values: texts, valueType: first.type)
            // A value the row can't hold exactly (a list element with a comma in it) stays a custom row.
            return row.condition == condition ? row : nil
        }
        switch condition {
        case .comparison(.path(let path), let comparator, .value(let value)):
            return row(path, .comparison(comparator), [value])
        case .comparison(.size(let path), let comparator, .value(.number(let number))):
            return DynamoDBFilterCondition(id: id, path: DynamoDBPathText.text(path), op: .size(comparator), values: [number.text], valueType: .number)
        case .between(.path(let path), .value(let low), .value(let high)):
            return row(path, .between, [low, high])
        case .in(.path(let path), let list):
            var values: [DynamoDBValue] = []
            for operand in list {
                guard case .value(let value) = operand else { return nil }
                values.append(value)
            }
            return row(path, .in, values)
        case .beginsWith(.path(let path), .value(let value)):
            return row(path, .beginsWith, [value])
        case .contains(.path(let path), .value(let value)):
            return row(path, .contains, [value])
        case .attributeExists(let path):
            return row(path, .exists, [])
        case .attributeNotExists(let path):
            return row(path, .notExists, [])
        case .attributeType(let path, .value(.string(let name))):
            guard let type = DynamoDBValueType(rawValue: name) else { return nil }
            return DynamoDBFilterCondition(id: id, path: DynamoDBPathText.text(path), op: .hasType, values: [], valueType: type)
        case .not(.beginsWith(.path(let path), .value(let value))):
            return row(path, .notBeginsWith, [value])
        case .not(.contains(.path(let path), .value(let value))):
            return row(path, .notContains, [value])
        case .not(.attributeType(let path, .value(.string(let name)))):
            guard let type = DynamoDBValueType(rawValue: name) else { return nil }
            return DynamoDBFilterCondition(id: id, path: DynamoDBPathText.text(path), op: .notHasType, values: [], valueType: type)
        default:
            return nil
        }
    }

    /// A value as an element of an "is one of" list.
    private static func listText(_ value: DynamoDBValue) -> String {
        let text = DynamoDBValueText.editing(value)
        let needsQuotes = text.isEmpty || text.contains { $0 == "," || $0 == "\"" } || text.first?.isWhitespace == true
            || text.last?.isWhitespace == true
        return needsQuotes ? "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : text
    }
}

/// Conditions that must all match (AND), any match (OR) or none match (NOT … OR …), and groups inside it.
public struct DynamoDBFilterGroup: Hashable, Sendable, Identifiable {
    /// How a group joins what's in it.
    public enum Match: String, Hashable, Sendable, Codable, CaseIterable {
        case all, any, none

        /// The match menu's wording.
        public var title: String {
            switch self {
            case .all: "Match all (AND)"
            case .any: "Match any (OR)"
            case .none: "Match none (NOT)"
            }
        }

        /// The words before each row: "Where" then "And", "Either" then "Or", "Neither" then "Nor".
        public func label(at index: Int) -> String {
            switch self {
            case .all: index == 0 ? "Where" : "And"
            case .any: index == 0 ? "Either" : "Or"
            case .none: index == 0 ? "Neither" : "Nor"
            }
        }
    }

    public var id: UUID
    public var match: Match
    public var items: [DynamoDBFilterItem]
    /// Off leaves the group, and everything in it, out of the filter.
    public var isEnabled: Bool

    public init(id: UUID = UUID(), match: Match = .all, items: [DynamoDBFilterItem] = [], isEnabled: Bool = true) {
        self.id = id
        self.match = match
        self.items = items
        self.isEnabled = isEnabled
    }

    /// The group's condition: its enabled, complete items joined as it matches them; nil when it has none.
    public var condition: DynamoDBCondition? {
        guard isEnabled else { return nil }
        let parts = items.compactMap { item -> DynamoDBCondition? in
            switch item {
            case .condition(let row): row.isEnabled ? row.condition : nil
            case .group(let group): group.condition
            }
        }
        switch match {
        case .all: return DynamoDBCondition.all(parts)
        case .any: return DynamoDBCondition.any(parts)
        case .none: return DynamoDBCondition.any(parts).map { .not($0) }
        }
    }

    /// Whether some row is switched on but can't make a condition yet.
    public var hasIncompleteRows: Bool {
        guard isEnabled else { return false }
        return items.contains { item in
            switch item {
            case .condition(let row): row.isEnabled && !row.isComplete
            case .group(let group): group.hasIncompleteRows
            }
        }
    }

    // MARK: Reading

    /// The group for a filter: an AND chain is "Match all", an OR chain "Match any", NOT of an OR chain (or NOT of
    /// anything the rows can't say themselves) "Match none", and a condition with no row of its own a custom row. Rows
    /// and groups take the IDs of `previous`'s items in the same places, so the panel keeps its rows while the text is
    /// typed.
    public static func reading(_ condition: DynamoDBCondition?, previous: DynamoDBFilterGroup? = nil) -> DynamoDBFilterGroup {
        let rootID = previous?.id ?? UUID()
        guard let condition else { return DynamoDBFilterGroup(id: rootID, match: previous?.match ?? .all) }
        if case .or = condition {
            return group(condition, id: rootID, previous: previous)
        }
        if case .and = condition {
            return group(condition, id: rootID, previous: previous)
        }
        if case .not(let inner) = condition, DynamoDBFilterCondition.reading(condition) == nil {
            return DynamoDBFilterGroup(id: rootID, match: .none, items: items(of: inner.disjuncts, previous: previous))
        }
        return DynamoDBFilterGroup(id: rootID, match: .all, items: items(of: [condition], previous: previous))
    }

    /// A group for an AND or OR chain.
    private static func group(_ condition: DynamoDBCondition, id: UUID, previous: DynamoDBFilterGroup?) -> DynamoDBFilterGroup {
        if case .or = condition {
            return DynamoDBFilterGroup(id: id, match: .any, items: items(of: condition.disjuncts, previous: previous))
        }
        return DynamoDBFilterGroup(id: id, match: .all, items: items(of: condition.conjuncts, previous: previous))
    }

    /// The items for a chain's operands, reusing `previous`'s IDs place by place.
    private static func items(of conditions: [DynamoDBCondition], previous: DynamoDBFilterGroup?) -> [DynamoDBFilterItem] {
        conditions.enumerated().map { offset, condition in
            let old = previous.flatMap { offset < $0.items.count ? $0.items[offset] : nil }
            switch condition {
            case .and, .or:
                return .group(group(condition, id: old?.id ?? UUID(), previous: old?.group))
            case .not(let inner):
                if let row = DynamoDBFilterCondition.reading(condition, id: old?.id ?? UUID()) { return .condition(row) }
                return .group(DynamoDBFilterGroup(id: old?.id ?? UUID(), match: .none, items: items(of: inner.disjuncts, previous: old?.group)))
            default:
                let id = old?.id ?? UUID()
                return .condition(DynamoDBFilterCondition.reading(condition, id: id) ?? DynamoDBFilterCondition(id: id, custom: condition))
            }
        }
    }

    // MARK: Finding

    /// The group with this ID, this one included.
    public func group(_ id: UUID) -> DynamoDBFilterGroup? {
        if self.id == id { return self }
        for item in items {
            if case .group(let group) = item, let found = group.group(id) { return found }
        }
        return nil
    }

    /// The row with this ID, anywhere inside.
    public func condition(_ id: UUID) -> DynamoDBFilterCondition? {
        for item in items {
            switch item {
            case .condition(let row): if row.id == id { return row }
            case .group(let group): if let found = group.condition(id) { return found }
            }
        }
        return nil
    }

    /// The item with this ID, anywhere inside.
    public func item(_ id: UUID) -> DynamoDBFilterItem? {
        for item in items {
            if item.id == id { return item }
            if case .group(let group) = item, let found = group.item(id) { return found }
        }
        return nil
    }

    /// The group holding the item with this ID, and the item's place in it.
    public func location(of id: UUID) -> (group: UUID, index: Int)? {
        for (index, item) in items.enumerated() {
            if item.id == id { return (self.id, index) }
            if case .group(let group) = item, let found = group.location(of: id) { return found }
        }
        return nil
    }

    // MARK: Changing

    /// Adds a row to a group (this one when `groupID` is nil or unknown), at `index` or at the end.
    public mutating func add(_ row: DynamoDBFilterCondition, to groupID: UUID? = nil, at index: Int? = nil) {
        insert(.condition(row), into: groupID, at: index)
    }

    /// Adds an empty group, and returns its ID.
    @discardableResult
    public mutating func addGroup(_ match: Match, to groupID: UUID? = nil, at index: Int? = nil) -> UUID {
        let group = DynamoDBFilterGroup(match: match)
        insert(.group(group), into: groupID, at: index)
        return group.id
    }

    /// Removes a row or a group with everything in it.
    public mutating func remove(_ id: UUID) {
        _ = removeItem(id)
    }

    /// Puts a copy of a row or group just after it, and returns the copy's ID.
    @discardableResult
    public mutating func duplicate(_ id: UUID) -> UUID? {
        guard let location = location(of: id), let item = item(id) else { return nil }
        let copy = item.copyWithNewIDs()
        insert(copy, into: location.group, at: location.index + 1)
        return copy.id
    }

    /// Moves a row or group into a group, at a place counted as if it were already gone from where it was. A group
    /// can't move into itself or a group inside it.
    public mutating func move(_ id: UUID, to groupID: UUID, at index: Int) {
        guard id != self.id, let item = item(id) else { return }
        if case .group(let moving) = item, moving.group(groupID) != nil { return }
        guard group(groupID) != nil, let removed = removeItem(id) else { return }
        insert(removed, into: groupID, at: index)
    }

    /// Changes a row in place.
    public mutating func updateCondition(_ id: UUID, _ change: (inout DynamoDBFilterCondition) -> Void) {
        for index in items.indices {
            switch items[index] {
            case .condition(var row):
                if row.id == id {
                    change(&row)
                    items[index] = .condition(row)
                    return
                }
            case .group(var group):
                if group.condition(id) != nil {
                    group.updateCondition(id, change)
                    items[index] = .group(group)
                    return
                }
            }
        }
    }

    /// Changes a group in place, this one included.
    public mutating func updateGroup(_ id: UUID, _ change: (inout DynamoDBFilterGroup) -> Void) {
        if self.id == id {
            change(&self)
            return
        }
        for index in items.indices {
            if case .group(var group) = items[index], group.group(id) != nil {
                group.updateGroup(id, change)
                items[index] = .group(group)
                return
            }
        }
    }

    private mutating func insert(_ item: DynamoDBFilterItem, into groupID: UUID?, at index: Int?) {
        let target = groupID.flatMap { group($0) != nil ? $0 : nil } ?? id
        updateGroup(target) { group in
            let position = min(max(0, index ?? group.items.count), group.items.count)
            group.items.insert(item, at: position)
        }
    }

    private mutating func removeItem(_ id: UUID) -> DynamoDBFilterItem? {
        if let index = items.firstIndex(where: { $0.id == id }) { return items.remove(at: index) }
        for index in items.indices {
            if case .group(var group) = items[index], let removed = group.removeItem(id) {
                items[index] = .group(group)
                return removed
            }
        }
        return nil
    }
}

/// A row or a group, in a group.
public enum DynamoDBFilterItem: Hashable, Sendable, Identifiable {
    case condition(DynamoDBFilterCondition)
    case group(DynamoDBFilterGroup)

    public var id: UUID {
        switch self {
        case .condition(let row): row.id
        case .group(let group): group.id
        }
    }

    public var condition: DynamoDBFilterCondition? {
        if case .condition(let row) = self { row } else { nil }
    }

    public var group: DynamoDBFilterGroup? {
        if case .group(let group) = self { group } else { nil }
    }

    /// A copy with new IDs throughout, for Duplicate.
    func copyWithNewIDs() -> DynamoDBFilterItem {
        switch self {
        case .condition(var row):
            row.id = UUID()
            return .condition(row)
        case .group(var group):
            group.id = UUID()
            group.items = group.items.map { $0.copyWithNewIDs() }
            return .group(group)
        }
    }
}
