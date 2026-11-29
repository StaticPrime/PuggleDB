import Foundation

/// The visual query builder's contents: conditions in groups, the fields to show (the projection) and the sort.
///
/// It turns itself into the query bar's three documents (`filter`, `projectionDocument`, `sortDocument`) and reads
/// them back (`init(filter:projection:sort:)`), so the builder and the query bar follow each other both ways. Anything
/// the builder has no row for becomes a custom row that holds it as written, so reading never loses part of a query.
/// Every condition, group, projection field and sort field has an ID, which dragging and dropping use to move them,
/// and its own switch, which leaves it out of the query without deleting it; so does each section's switch.
public struct QueryBuilder: Hashable, Sendable, Codable {
    /// The top-level group. Its match is usually "all" (an implicit AND).
    public var root: ConditionGroup
    public var projection: [ProjectionField]
    public var sort: [SortField]
    /// Each section's switch: off leaves the whole section out of the query.
    public var isQueryEnabled: Bool
    public var isProjectionEnabled: Bool
    public var isSortEnabled: Bool

    public init(root: ConditionGroup = ConditionGroup(), projection: [ProjectionField] = [], sort: [SortField] = [],
                isQueryEnabled: Bool = true, isProjectionEnabled: Bool = true, isSortEnabled: Bool = true) {
        self.root = root
        self.projection = projection
        self.sort = sort
        self.isQueryEnabled = isQueryEnabled
        self.isProjectionEnabled = isProjectionEnabled
        self.isSortEnabled = isSortEnabled
    }

    /// Whether there's nothing in it.
    public var isEmpty: Bool { root.items.isEmpty && projection.isEmpty && sort.isEmpty }

    // MARK: Documents

    /// The query: `{}` when there are no conditions (or the section is off).
    public var filter: BSONDocument { isQueryEnabled ? root.filterDocument(isRoot: true) : [:] }

    /// `{ name: 1, email: 1 }`, or nil when no fields are chosen (or the section is off).
    public var projectionDocument: BSONDocument? {
        guard isProjectionEnabled else { return nil }
        var document = BSONDocument()
        for field in projection where field.isEnabled && !field.field.isEmpty && document[field.field] == nil {
            document.append(field.field, field.projectionValue)
        }
        return document.isEmpty ? nil : document
    }

    /// `{ lastName: 1, age: -1 }`, in the builder's order, or nil when there's no sort (or the section is off).
    public var sortDocument: BSONDocument? {
        guard isSortEnabled else { return nil }
        var document = BSONDocument()
        for field in sort where field.isEnabled && !field.field.isEmpty && document[field.field] == nil {
            document.append(field.field, field.sortValue)
        }
        return document.isEmpty ? nil : document
    }

    /// Reads the query bar's documents into rows. What has no row of its own becomes a custom row.
    public init(filter: BSONDocument, projection: BSONDocument?, sort: BSONDocument?) {
        let projectionFields = (projection ?? [:]).map { element -> ProjectionField in
            switch Self.flag(element.value) {
            case let include?: ProjectionField(field: element.key, include: include)
            case nil: ProjectionField(field: element.key, custom: element.value)
            }
        }
        let sortFields = (sort ?? [:]).map { element -> SortField in
            switch element.value.exactInteger {
            case .some(1): SortField(field: element.key, ascending: true)
            case .some(-1): SortField(field: element.key, ascending: false)
            default: SortField(field: element.key, custom: element.value)
            }
        }
        self.init(root: ConditionGroup(filter: filter), projection: projectionFields, sort: sortFields)
    }

    /// Reads the query bar's documents into rows, keeping this builder's switches and the IDs of rows that read back
    /// the same (so a row being edited keeps its place).
    public func reading(filter: BSONDocument, projection: BSONDocument?, sort: BSONDocument?) -> QueryBuilder {
        var read = QueryBuilder(filter: filter, projection: projection, sort: sort)
        read.isQueryEnabled = isQueryEnabled
        read.isProjectionEnabled = isProjectionEnabled
        read.isSortEnabled = isSortEnabled
        // Rows switched off aren't in the query bar: keep them, at the end of their section.
        let disabledItems = root.items.filter { !$0.isEnabled }
        read.root.items.append(contentsOf: disabledItems)
        read.projection.append(contentsOf: self.projection.filter { !$0.isEnabled })
        read.sort.append(contentsOf: self.sort.filter { !$0.isEnabled })
        if isQueryEnabled { read.root.adoptIDs(from: root) } else { read.root = root }
        if !isProjectionEnabled { read.projection = self.projection }
        if !isSortEnabled { read.sort = self.sort }
        return read
    }

    private static func flag(_ value: BSONValue) -> Bool? {
        switch value {
        case .bool(let flag): flag
        case .int32, .int64, .double:
            switch value.exactInteger {
            case .some(0): false
            case .some(1): true
            default: nil
            }
        default: nil
        }
    }

    // MARK: Finding things

    /// The group with this ID (the root included).
    public func group(_ id: UUID) -> ConditionGroup? { root.group(id) }

    /// The condition with this ID, anywhere.
    public func condition(_ id: UUID) -> Condition? { root.condition(id) }

    /// The group holding the item with this ID, and the item's position in it.
    public func location(of id: UUID) -> (group: UUID, index: Int)? { root.location(of: id) }

    // MARK: Changing conditions

    /// Adds a condition to a group (the root when `groupID` is nil or unknown), at `index` or at the end.
    public mutating func add(_ condition: Condition, to groupID: UUID? = nil, at index: Int? = nil) {
        insert(.condition(condition), into: groupID, at: index)
    }

    /// Adds an empty group to a group, and returns its ID.
    @discardableResult
    public mutating func addGroup(_ match: ConditionGroup.Match, to groupID: UUID? = nil, at index: Int? = nil,
                                  with items: [ConditionItem] = []) -> UUID {
        let group = ConditionGroup(match: match, items: items)
        insert(.group(group), into: groupID, at: index)
        return group.id
    }

    /// Removes a condition or a group (with everything in it). The root can't be removed.
    public mutating func remove(_ id: UUID) {
        _ = root.removeItem(id)
    }

    /// Puts a copy of a condition (or a group, with copies of everything in it) just after it, and returns the copy's ID.
    @discardableResult
    public mutating func duplicate(_ id: UUID) -> UUID? {
        guard let location = location(of: id), let item = root.item(id) else { return nil }
        let copy = item.copyWithNewIDs()
        insert(copy, into: location.group, at: location.index + 1)
        return copy.id
    }

    /// Moves a condition or group into a group, at a position counted as if it were already gone from where it was.
    /// A group can't move into itself or a group inside it.
    public mutating func move(_ id: UUID, to groupID: UUID, at index: Int) {
        guard id != root.id, let item = root.item(id) else { return }
        if case .group(let group) = item, group.group(groupID) != nil { return }
        guard root.group(groupID) != nil, let removed = root.removeItem(id) else { return }
        insert(removed, into: groupID, at: index)
    }

    /// Changes a condition in place.
    public mutating func updateCondition(_ id: UUID, _ change: (inout Condition) -> Void) {
        root.updateCondition(id, change)
    }

    /// Changes a group in place (its match, its array, its switch).
    public mutating func updateGroup(_ id: UUID, _ change: (inout ConditionGroup) -> Void) {
        root.updateGroup(id, change)
    }

    /// Changes a group's match (all, any, none, or array elements).
    public mutating func setMatch(_ match: ConditionGroup.Match, of groupID: UUID) {
        root.updateGroup(groupID) { $0.match = match }
    }

    /// A field dropped onto a condition: the condition takes the field and its value, and keeps its operator.
    public mutating func dropField(_ field: String, value: BSONValue?, onto conditionID: UUID) {
        updateCondition(conditionID) { condition in
            condition.field = field
            guard let value, condition.op.takesValue else { return }
            if condition.op.takesList {
                condition.value = .array([value])
            } else if condition.op.takesRange {
                condition.value = .array([value, value])
            } else if condition.op.takesText || condition.op == .matchesRegex {
                condition.value = .string(value.stringValue ?? ShellSyntax.format(value))
            } else if condition.op != .hasType && condition.op != .doesNotHaveType && condition.op != .arraySize {
                condition.value = value
            }
        }
    }

    /// Switches every section and row back on, and removes every condition, field and sort.
    public mutating func clear() {
        root = ConditionGroup(id: root.id, match: .all, items: [])
        projection = []
        sort = []
    }

    private mutating func insert(_ item: ConditionItem, into groupID: UUID?, at index: Int?) {
        let target = groupID.flatMap { root.group($0) != nil ? $0 : nil } ?? root.id
        root.updateGroup(target) { group in
            let position = min(max(0, index ?? group.items.count), group.items.count)
            group.items.insert(item, at: position)
        }
    }

    // MARK: Changing the projection and the sort

    /// Adds a field to the projection (or changes whether it's shown, if it's there).
    public mutating func project(_ field: String, include: Bool, at index: Int? = nil) {
        if let existing = projection.firstIndex(where: { $0.field == field }) {
            projection[existing].include = include
            projection[existing].custom = nil
            return
        }
        projection.insert(ProjectionField(field: field, include: include), at: min(max(0, index ?? projection.count), projection.count))
    }

    /// Adds a field to the sort (or changes its direction, if it's there).
    public mutating func sortBy(_ field: String, ascending: Bool, at index: Int? = nil) {
        if let existing = sort.firstIndex(where: { $0.field == field }) {
            sort[existing].ascending = ascending
            sort[existing].custom = nil
            return
        }
        sort.insert(SortField(field: field, ascending: ascending), at: min(max(0, index ?? sort.count), sort.count))
    }

    /// Changes one projection field in place (its name, whether it's shown, its switch), found by its ID, so two
    /// rows with the same name (or none yet) are told apart.
    public mutating func updateProjectionField(_ id: UUID, _ change: (inout ProjectionField) -> Void) {
        guard let index = projection.firstIndex(where: { $0.id == id }) else { return }
        change(&projection[index])
    }

    /// Changes one sort field in place (its name, its direction, its switch), found by its ID.
    public mutating func updateSortField(_ id: UUID, _ change: (inout SortField) -> Void) {
        guard let index = sort.firstIndex(where: { $0.id == id }) else { return }
        change(&sort[index])
    }

    public mutating func moveProjectionField(_ id: UUID, to index: Int) {
        Self.move(id, in: &projection, to: index)
    }

    public mutating func moveSortField(_ id: UUID, to index: Int) {
        Self.move(id, in: &sort, to: index)
    }

    private static func move<Element: Identifiable<UUID>>(_ id: UUID, in list: inout [Element], to index: Int) {
        guard let from = list.firstIndex(where: { $0.id == id }) else { return }
        let element = list.remove(at: from)
        list.insert(element, at: min(max(0, index > from ? index - 1 : index), list.count))
    }

    /// The projection both shows and hides fields, which the server refuses, except for hiding `_id` among shown
    /// fields.
    public var projectionMixesModes: Bool {
        let enabled = projection.filter { $0.isEnabled && $0.custom == nil }
        let shown = enabled.contains { $0.include }
        let hidden = enabled.contains { !$0.include && $0.field != "_id" }
        return shown && hidden
    }
}

// MARK: - Groups

/// Conditions that must all match (AND), any match (OR), none match (NOR), or that an array's elements must match
/// ($elemMatch), and groups inside it.
public struct ConditionGroup: Hashable, Sendable, Codable, Identifiable {
    public enum Match: String, Hashable, Sendable, Codable, CaseIterable {
        case all, any, none
        /// At least one element of `arrayField` matches every condition (`$elemMatch`).
        case arrayElement

        /// The match menu's wording.
        public var title: String {
            switch self {
            case .all: "Match all ($and)"
            case .any: "Match any ($or)"
            case .none: "Match none ($nor)"
            case .arrayElement: "Has array element matching"
            }
        }

        /// The operator it becomes: `$and`, `$or`, `$nor` or `$elemMatch`.
        public var queryOperator: String {
            switch self {
            case .all: "$and"
            case .any: "$or"
            case .none: "$nor"
            case .arrayElement: "$elemMatch"
            }
        }

        /// The words before each condition: "Where" then "And", "Either" then "Or", "Neither" then "Nor".
        public func label(at index: Int) -> String {
            switch self {
            case .all, .arrayElement: index == 0 ? "Where" : "And"
            case .any: index == 0 ? "Either" : "Or"
            case .none: index == 0 ? "Neither" : "Nor"
            }
        }
    }

    public var id: UUID
    public var match: Match
    public var items: [ConditionItem]
    /// For an array-element group: the array its elements come from.
    public var arrayField: String
    /// Off leaves the group (and everything in it) out of the query.
    public var isEnabled: Bool

    public init(id: UUID = UUID(), match: Match = .all, items: [ConditionItem] = [], arrayField: String = "", isEnabled: Bool = true) {
        self.id = id
        self.match = match
        self.items = items
        self.arrayField = arrayField
        self.isEnabled = isEnabled
    }

    /// The conditions directly in this group (not in groups inside it).
    public var conditions: [Condition] { items.compactMap(\.condition) }

    /// This group as a filter document. An "all" group whose conditions don't clash is written as one document of
    /// fields (`{ status: "A", qty: { $lt: 30 } }`), the way people write queries by hand; otherwise it's `$and`,
    /// `$or` or `$nor` with a document per item. An array-element group is `{ array: { $elemMatch: … } }`. Empty
    /// groups, rows switched off and conditions without a field are left out.
    public func filterDocument(isRoot: Bool = false) -> BSONDocument {
        if match == .arrayElement { return elementMatchDocument() }
        let parts = enabledParts()
        if parts.isEmpty { return [:] }
        if match == .all, let merged = Self.merge(parts) { return merged }
        if parts.count == 1, let only = parts.first, match != .none, isRoot || match == .all { return only }
        return [match.queryOperator: .array(parts.map(BSONValue.document))]
    }

    private func enabledParts() -> [BSONDocument] {
        items.compactMap { item -> BSONDocument? in
            guard item.isEnabled else { return nil }
            switch item {
            case .condition(let condition):
                return condition.isComplete ? condition.filterDocument : nil
            case .group(let group):
                let document = group.filterDocument()
                return document.isEmpty ? nil : document
            }
        }
    }

    /// `{ array: { $elemMatch: { … } } }`: conditions on the element itself (no field) give operators, conditions on
    /// the element's fields give fields.
    private func elementMatchDocument() -> BSONDocument {
        guard !arrayField.isEmpty else { return [:] }
        var inner = BSONDocument()
        var parts: [BSONDocument] = []
        for item in items where item.isEnabled {
            switch item {
            case .condition(let condition) where condition.field.isEmpty:
                guard condition.isCompleteIgnoringField else { continue }
                if case .document(let operators) = condition.elementExpression {
                    parts.append(operators)
                }
            case .condition(let condition):
                if condition.isComplete { parts.append(condition.filterDocument) }
            case .group(let group):
                let document = group.filterDocument()
                if !document.isEmpty { parts.append(document) }
            }
        }
        guard !parts.isEmpty else { return [:] }
        if let merged = Self.merge(parts) {
            inner = merged
        } else {
            inner = ["$and": .array(parts.map(BSONValue.document))]
        }
        return BSONDocument(elements: [BSONElement(key: arrayField, value: .document(["$elemMatch": .document(inner)]))])
    }

    /// Several documents as one, when no field appears twice with clashing conditions: `{ a: { $gt: 1 } }` and
    /// `{ a: { $lt: 5 } }` become `{ a: { $gt: 1, $lt: 5 } }`. Nil when they can't be combined.
    static func merge(_ parts: [BSONDocument]) -> BSONDocument? {
        var merged = BSONDocument()
        for part in parts {
            for element in part {
                guard let existing = merged[element.key] else {
                    merged.append(element.key, element.value)
                    continue
                }
                // Two operator documents with different operators combine; anything else needs $and.
                guard case .document(var combined) = existing, case .document(let more) = element.value,
                      Self.isOperatorDocument(combined), Self.isOperatorDocument(more),
                      Set(combined.keys).isDisjoint(with: more.keys), !element.key.hasPrefix("$") else { return nil }
                for inner in more { combined.append(inner.key, inner.value) }
                merged[element.key] = .document(combined)
            }
        }
        return merged
    }

    static func isOperatorDocument(_ document: BSONDocument) -> Bool {
        !document.isEmpty && document.keys.allSatisfy { $0.hasPrefix("$") }
    }

    /// Reads a filter document into a group. What has no row of its own becomes a custom row.
    public init(filter: BSONDocument, match: Match = .all) {
        var items: [ConditionItem] = []
        for element in filter {
            switch element.key {
            case "$and", "$or", "$nor":
                guard case .array(let parts) = element.value, !parts.isEmpty,
                      parts.allSatisfy({ if case .document = $0 { true } else { false } }) else {
                    items.append(.condition(Condition(field: element.key, custom: element.value)))
                    continue
                }
                let inner: Match = element.key == "$and" ? .all : element.key == "$or" ? .any : .none
                var groupItems: [ConditionItem] = []
                for case .document(let document) in parts {
                    let group = ConditionGroup(filter: document, match: .all)
                    // A part with one condition (or one group) goes straight into the group; a part with several
                    // conditions is its own "all" group.
                    if group.items.count == 1, let only = group.items.first {
                        groupItems.append(only)
                    } else {
                        groupItems.append(.group(group))
                    }
                }
                if inner == match, filter.count == 1 {
                    items.append(contentsOf: groupItems)
                } else {
                    items.append(.group(ConditionGroup(match: inner, items: groupItems)))
                }
            case "$text":
                if case .document(let text) = element.value, text.count == 1, let search = text["$search"]?.stringValue {
                    items.append(.condition(Condition(field: "", op: .textSearch, value: .string(search))))
                } else {
                    items.append(.condition(Condition(field: element.key, custom: element.value)))
                }
            default:
                if element.key.hasPrefix("$") {
                    items.append(.condition(Condition(field: element.key, custom: element.value)))
                } else if let group = Self.elementMatchGroup(field: element.key, value: element.value) {
                    items.append(.group(group))
                } else {
                    items.append(contentsOf: Condition.conditions(field: element.key, value: element.value).map(ConditionItem.condition))
                }
            }
        }
        self.init(match: match, items: items)
    }

    /// `{ array: { $elemMatch: { … } } }` as an array-element group, or nil when the value isn't one.
    private static func elementMatchGroup(field: String, value: BSONValue) -> ConditionGroup? {
        guard case .document(let document) = value, document.count == 1, case .document(let inner)? = document["$elemMatch"],
              !inner.isEmpty else { return nil }
        let items: [ConditionItem]
        if isOperatorDocument(inner) {
            // Conditions on the element itself.
            items = Condition.conditions(field: "", value: .document(inner)).map(ConditionItem.condition)
        } else {
            items = ConditionGroup(filter: inner).items
        }
        return ConditionGroup(match: .arrayElement, items: items, arrayField: field)
    }

    /// Takes the IDs of the other group's rows that read back the same, in order, so editing the query bar doesn't
    /// replace rows that didn't change.
    mutating func adoptIDs(from other: ConditionGroup) {
        if other.match == match, other.arrayField == arrayField { id = other.id }
        var unused = other.items
        for index in items.indices {
            guard let match = unused.firstIndex(where: { $0.readsSame(as: items[index]) }) else { continue }
            let old = unused.remove(at: match)
            switch (items[index], old) {
            case (.condition(var condition), .condition(let previous)):
                condition.id = previous.id
                items[index] = .condition(condition)
            case (.group(var group), .group(let previous)):
                group.adoptIDs(from: previous)
                group.id = previous.id
                items[index] = .group(group)
            default:
                break
            }
        }
    }

    // MARK: Finding and changing items

    func group(_ id: UUID) -> ConditionGroup? {
        if self.id == id { return self }
        for case .group(let inner) in items {
            if let found = inner.group(id) { return found }
        }
        return nil
    }

    func condition(_ id: UUID) -> Condition? {
        for item in items {
            switch item {
            case .condition(let condition) where condition.id == id: return condition
            case .group(let inner): if let found = inner.condition(id) { return found }
            default: break
            }
        }
        return nil
    }

    func item(_ id: UUID) -> ConditionItem? {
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
    mutating func removeItem(_ id: UUID) -> ConditionItem? {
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

    mutating func updateGroup(_ id: UUID, _ change: (inout ConditionGroup) -> Void) {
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

    mutating func updateCondition(_ id: UUID, _ change: (inout Condition) -> Void) {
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

/// A condition or a group, in a group.
public enum ConditionItem: Hashable, Sendable, Codable, Identifiable {
    case condition(Condition)
    case group(ConditionGroup)

    public var id: UUID {
        switch self {
        case .condition(let condition): condition.id
        case .group(let group): group.id
        }
    }

    public var condition: Condition? {
        if case .condition(let condition) = self { condition } else { nil }
    }

    public var group: ConditionGroup? {
        if case .group(let group) = self { group } else { nil }
    }

    public var isEnabled: Bool {
        switch self {
        case .condition(let condition): condition.isEnabled
        case .group(let group): group.isEnabled
        }
    }

    /// A copy with new IDs throughout, for Duplicate.
    func copyWithNewIDs() -> ConditionItem {
        switch self {
        case .condition(var condition):
            condition.id = UUID()
            return .condition(condition)
        case .group(var group):
            group.id = UUID()
            group.items = group.items.map { $0.copyWithNewIDs() }
            return .group(group)
        }
    }

    /// Whether the two would write the same query (IDs aside).
    func readsSame(as other: ConditionItem) -> Bool {
        switch (self, other) {
        case (.condition(let left), .condition(let right)):
            left.field == right.field && left.filterDocument == right.filterDocument
        case (.group(let left), .group(let right)):
            left.match == right.match && left.arrayField == right.arrayField && left.filterDocument() == right.filterDocument()
        default:
            false
        }
    }
}

// MARK: - Conditions

/// One condition on one field: "status equals "A"", "qty is less than 30", "tags is in ["red", "blank"]".
public struct Condition: Hashable, Sendable, Codable, Identifiable {
    public var id: UUID
    /// The field, as a dotted path: "address.city". Empty for a condition on an array element itself, and for text
    /// search. For a custom row it may be a top-level operator such as "$expr".
    public var field: String
    public var op: ConditionOperator
    /// What the operator compares with. For the list operators, an array; for the ranges, a two-item array (from,
    /// to); for the text operators, the text as a string; for "has type", the type's alias as a string; for "array
    /// size", a number; for a custom row, everything after the field name as written; ignored by "exists".
    public var value: BSONValue
    /// For the text operators: ignore upper and lower case.
    public var ignoresCase: Bool
    /// Off leaves the condition out of the query.
    public var isEnabled: Bool

    public init(id: UUID = UUID(), field: String, op: ConditionOperator = .equals, value: BSONValue = .null,
                ignoresCase: Bool = false, isEnabled: Bool = true) {
        self.id = id
        self.field = field
        self.op = op
        self.value = value
        self.ignoresCase = ignoresCase
        self.isEnabled = isEnabled
    }

    /// A custom row: `{ field: value }` exactly as written, for what the builder has no row for.
    public init(field: String, custom value: BSONValue) {
        self.init(field: field, op: .custom, value: value)
    }

    private enum CodingKeys: String, CodingKey {
        case id, field, op, value, ignoresCase, isEnabled
    }

    /// The value is kept as canonical Extended JSON (`{"v": …}`), so every type survives saving and reading back.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        field = try container.decode(String.self, forKey: .field)
        op = try container.decode(ConditionOperator.self, forKey: .op)
        ignoresCase = try container.decodeIfPresent(Bool.self, forKey: .ignoresCase) ?? false
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        let text = try container.decode(String.self, forKey: .value)
        guard let wrapped = try? ExtendedJSON.parseStoredDocument(text), let value = wrapped["v"] else {
            throw DecodingError.dataCorruptedError(forKey: .value, in: container, debugDescription: "The condition's value isn't Extended JSON.")
        }
        self.value = value
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(field, forKey: .field)
        try container.encode(op, forKey: .op)
        try container.encode(ignoresCase, forKey: .ignoresCase)
        try container.encode(isEnabled, forKey: .isEnabled)
        try container.encode(ExtendedJSON.canonicalString(["v": value]), forKey: .value)
    }

    /// A condition for a field dragged in from the results: "equals" its value, or "exists" when no value came with
    /// it. Objects and arrays start as "exists" too: comparing a whole object is rarely what's meant.
    public static func forDroppedField(_ field: String, value: BSONValue?) -> Condition {
        guard let value else { return Condition(field: field, op: .exists, value: .bool(true)) }
        switch value {
        case .document, .array: return Condition(field: field, op: .exists, value: .bool(true))
        default: return Condition(field: field, op: .equals, value: value)
        }
    }

    /// Whether it can go in a query: it names a field (text search needs none), and list and range operators have
    /// their values.
    public var isComplete: Bool {
        guard !field.isEmpty || op == .textSearch else { return false }
        return isCompleteIgnoringField
    }

    var isCompleteIgnoringField: Bool {
        if op.takesList { if case .array = value { return true } else { return false } }
        if op.takesRange { if case .array(let bounds) = value, bounds.count == 2 { return true } else { return false } }
        return true
    }

    /// `{ field: <condition> }` (text search: `{ $text: { $search: … } }`; a custom row: `{ field: value }` as written).
    public var filterDocument: BSONDocument {
        switch op {
        case .textSearch: return ["$text": .document(["$search": .string(text)])]
        case .custom: return BSONDocument(elements: [BSONElement(key: field, value: value)])
        default: return BSONDocument(elements: [BSONElement(key: field, value: expression)])
        }
    }

    /// What goes after the field name.
    public var expression: BSONValue {
        switch op {
        case .equals:
            // A document of operators would read as operators: compare with $eq instead. A regex matches as a pattern.
            if case .document(let document) = value, ConditionGroup.isOperatorDocument(document) {
                return .document(["$eq": value])
            }
            return value
        case .notEquals: return .document(["$ne": value])
        case .greaterThan: return .document(["$gt": value])
        case .greaterThanOrEqual: return .document(["$gte": value])
        case .lessThan: return .document(["$lt": value])
        case .lessThanOrEqual: return .document(["$lte": value])
        case .between, .betweenExclusive, .betweenFromInclusive, .betweenToInclusive:
            let bounds = value.arrayValue ?? []
            let from = bounds.first ?? .null
            let to = bounds.count > 1 ? bounds[1] : .null
            let lower = op == .between || op == .betweenFromInclusive ? "$gte" : "$gt"
            let upper = op == .between || op == .betweenToInclusive ? "$lte" : "$lt"
            return .document(BSONDocument(elements: [BSONElement(key: lower, value: from), BSONElement(key: upper, value: to)]))
        case .isOneOf: return .document(["$in": listValue])
        case .isNotOneOf: return .document(["$nin": listValue])
        case .containsAll: return .document(["$all": listValue])
        case .exists: return .document(["$exists": .bool(true)])
        case .doesNotExist: return .document(["$exists": .bool(false)])
        case .isNull: return .null
        case .isNotNull: return .document(["$ne": .null])
        case .contains: return regexDocument(Self.escaped(text))
        case .beginsWith: return regexDocument("^" + Self.escaped(text))
        case .endsWith: return regexDocument(Self.escaped(text) + "$")
        case .doesNotContain: return notRegex(Self.escaped(text))
        case .doesNotBeginWith: return notRegex("^" + Self.escaped(text))
        case .doesNotEndWith: return notRegex(Self.escaped(text) + "$")
        case .matchesRegex:
            if case .regex(let regex) = value { return .document(["$regex": .string(regex.pattern), "$options": .string(regex.options)]) }
            return regexDocument(text)
        case .hasType:
            return .document(["$type": value.stringValue.map(BSONValue.string) ?? value])
        case .doesNotHaveType:
            return .document(["$not": .document(["$type": value.stringValue.map(BSONValue.string) ?? value])])
        case .arraySize:
            return .document(["$size": .integer(value.exactInteger ?? 0)])
        case .textSearch:
            return .document(["$search": .string(text)])
        case .custom:
            return value
        }
    }

    /// The operators for a condition on an array element itself: `{ $gte: 80 }`; equality is `{ $eq: … }`.
    var elementExpression: BSONValue {
        switch op {
        case .equals: return .document(["$eq": value])
        case .isNull: return .document(["$eq": .null])
        default:
            if case .document = expression { return expression }
            return .document(["$eq": expression])
        }
    }

    private var listValue: BSONValue {
        if case .array = value { return value }
        return .array([value])
    }

    /// The text of the text operators, whatever type `value` holds.
    public var text: String {
        switch value {
        case .string(let string): string
        case .regex(let regex): regex.pattern
        case .null: ""
        default: ShellSyntax.format(value)
        }
    }

    private func regexDocument(_ pattern: String) -> BSONValue {
        ignoresCase ? .document(["$regex": .string(pattern), "$options": .string("i")]) : .document(["$regex": .string(pattern)])
    }

    private func notRegex(_ pattern: String) -> BSONValue {
        .document(["$not": .regex(BSONRegex(pattern: pattern, options: ignoresCase ? "i" : ""))])
    }

    /// Regular-expression special characters escaped, so the text matches as it's written.
    static func escaped(_ text: String) -> String {
        var result = ""
        for character in text {
            if "\\^$.|?*+()[]{}/".contains(character) { result.append("\\") }
            result.append(character)
        }
        return result
    }

    /// The text a pattern matches literally, or nil when it uses any special character unescaped.
    static func literal(_ pattern: Substring) -> String? {
        var result = ""
        var escaping = false
        for character in pattern {
            if escaping {
                guard "\\^$.|?*+()[]{}/".contains(character) else { return nil }
                result.append(character)
                escaping = false
            } else if character == "\\" {
                escaping = true
            } else if "^$.|?*+()[]{}".contains(character) {
                return nil
            } else {
                result.append(character)
            }
        }
        return escaping ? nil : result
    }

    /// The conditions a field's value in a filter stands for. What has no condition of its own is a custom row.
    static func conditions(field: String, value: BSONValue) -> [Condition] {
        guard case .document(let document) = value, ConditionGroup.isOperatorDocument(document) else {
            // A plain value (or a document of fields): equality. A regex value is a pattern match; null is "is null".
            if case .regex(let regex) = value { return [Self.fromRegex(field: field, pattern: regex.pattern, options: regex.options)] }
            if value == .null { return [Condition(field: field, op: .isNull)] }
            return [Condition(field: field, op: .equals, value: value)]
        }
        if let conditions = Self.knownConditions(field: field, document: document) { return conditions }
        return [Condition(field: field, custom: value)]
    }

    /// The conditions an operator document stands for, or nil when any operator in it has no condition.
    private static func knownConditions(field: String, document: BSONDocument) -> [Condition]? {
        // A $regex with its $options is one condition.
        if let pattern = document["$regex"] {
            let options = document["$options"]?.stringValue ?? ""
            guard document.keys.allSatisfy({ $0 == "$regex" || $0 == "$options" }) else { return nil }
            switch pattern {
            case .string(let text): return [Self.fromRegex(field: field, pattern: text, options: options)]
            case .regex(let regex): return [Self.fromRegex(field: field, pattern: regex.pattern, options: regex.options + options)]
            default: return nil
            }
        }
        // A lower and an upper bound together are a range.
        let keys = Set(document.keys)
        if document.count == 2, let lowerKey = keys.first(where: { $0 == "$gt" || $0 == "$gte" }),
           let upperKey = keys.first(where: { $0 == "$lt" || $0 == "$lte" }), let from = document[lowerKey], let to = document[upperKey] {
            let op: ConditionOperator = switch (lowerKey, upperKey) {
            case ("$gte", "$lte"): .between
            case ("$gt", "$lt"): .betweenExclusive
            case ("$gte", "$lt"): .betweenFromInclusive
            default: .betweenToInclusive
            }
            return [Condition(field: field, op: op, value: .array([from, to]))]
        }
        var conditions: [Condition] = []
        for element in document {
            let operand = element.value
            switch element.key {
            case "$eq": conditions.append(operand == .null ? Condition(field: field, op: .isNull) : Condition(field: field, op: .equals, value: operand))
            case "$ne": conditions.append(operand == .null ? Condition(field: field, op: .isNotNull) : Condition(field: field, op: .notEquals, value: operand))
            case "$gt": conditions.append(Condition(field: field, op: .greaterThan, value: operand))
            case "$gte": conditions.append(Condition(field: field, op: .greaterThanOrEqual, value: operand))
            case "$lt": conditions.append(Condition(field: field, op: .lessThan, value: operand))
            case "$lte": conditions.append(Condition(field: field, op: .lessThanOrEqual, value: operand))
            case "$in", "$nin", "$all":
                guard case .array = operand else { return nil }
                let op: ConditionOperator = element.key == "$in" ? .isOneOf : element.key == "$nin" ? .isNotOneOf : .containsAll
                conditions.append(Condition(field: field, op: op, value: operand))
            case "$exists":
                guard let exists = Self.truth(operand) else { return nil }
                conditions.append(Condition(field: field, op: exists ? .exists : .doesNotExist, value: .bool(exists)))
            case "$type":
                guard Self.isTypeOperand(operand) else { return nil }
                conditions.append(Condition(field: field, op: .hasType, value: operand))
            case "$size":
                guard operand.exactInteger != nil else { return nil }
                conditions.append(Condition(field: field, op: .arraySize, value: operand))
            case "$not":
                switch operand {
                case .regex(let regex):
                    guard let condition = Self.negatedRegex(field: field, regex: regex) else { return nil }
                    conditions.append(condition)
                case .document(let inner) where inner.count == 1:
                    guard let type = inner["$type"], Self.isTypeOperand(type) else { return nil }
                    conditions.append(Condition(field: field, op: .doesNotHaveType, value: type))
                default:
                    return nil
                }
            default:
                return nil
            }
        }
        return conditions
    }

    private static func isTypeOperand(_ value: BSONValue) -> Bool {
        switch value {
        case .string, .int32, .int64, .double: true
        default: false
        }
    }

    private static func truth(_ value: BSONValue) -> Bool? {
        switch value {
        case .bool(let flag): flag
        case .int32, .int64, .double: value.exactInteger.map { $0 != 0 }
        default: nil
        }
    }

    /// `$not` with a pattern: doesn't contain, doesn't begin with or doesn't end with, when the pattern is literal text.
    private static func negatedRegex(field: String, regex: BSONRegex) -> Condition? {
        guard regex.options.allSatisfy({ $0 == "i" }) else { return nil }
        let pattern = regex.pattern
        let hasStart = pattern.hasPrefix("^")
        let hasEnd = pattern.hasSuffix("$") && !pattern.hasSuffix("\\$")
        guard !(hasStart && hasEnd) else { return nil }
        var body = Substring(pattern)
        if hasStart { body = body.dropFirst() }
        if hasEnd { body = body.dropLast() }
        guard let text = literal(body), !text.isEmpty else { return nil }
        let op: ConditionOperator = hasStart ? .doesNotBeginWith : hasEnd ? .doesNotEndWith : .doesNotContain
        return Condition(field: field, op: op, value: .string(text), ignoresCase: regex.options.contains("i"))
    }

    /// A pattern as the friendliest text condition that means the same: contains, begins with, ends with, or a
    /// regular expression.
    private static func fromRegex(field: String, pattern: String, options: String) -> Condition {
        let otherOptions = options.filter { $0 != "i" }
        let ignoresCase = options.contains("i")
        if otherOptions.isEmpty {
            let hasStart = pattern.hasPrefix("^")
            let hasEnd = pattern.hasSuffix("$") && !pattern.hasSuffix("\\$")
            var body = Substring(pattern)
            if hasStart { body = body.dropFirst() }
            if hasEnd { body = body.dropLast() }
            if let text = literal(body), !text.isEmpty, !(hasStart && hasEnd) {
                let op: ConditionOperator = hasStart ? .beginsWith : hasEnd ? .endsWith : .contains
                return Condition(field: field, op: op, value: .string(text), ignoresCase: ignoresCase)
            }
        }
        return Condition(field: field, op: .matchesRegex, value: .regex(BSONRegex(pattern: pattern, options: options)))
    }
}

/// What a condition checks.
public enum ConditionOperator: String, Hashable, Sendable, Codable, CaseIterable {
    case equals, notEquals
    case contains, doesNotContain, beginsWith, doesNotBeginWith, endsWith, doesNotEndWith
    case isNull, isNotNull, exists, doesNotExist
    case isOneOf, isNotOneOf, containsAll
    case greaterThan, greaterThanOrEqual, lessThan, lessThanOrEqual
    /// From ≤ value ≤ to.
    case between
    /// From < value < to.
    case betweenExclusive
    /// From ≤ value < to.
    case betweenFromInclusive
    /// From < value ≤ to.
    case betweenToInclusive
    case hasType, doesNotHaveType
    case matchesRegex, arraySize
    /// Text search over the collection's text index (`$text`); it has no field.
    case textSearch
    /// Written as it is in the query bar: something the builder has no condition for.
    case custom

    /// How the operator menu writes it.
    public var title: String {
        switch self {
        case .equals: "equals"
        case .notEquals: "doesn’t equal"
        case .contains: "contains"
        case .doesNotContain: "doesn’t contain"
        case .beginsWith: "starts with"
        case .doesNotBeginWith: "doesn’t start with"
        case .endsWith: "ends with"
        case .doesNotEndWith: "doesn’t end with"
        case .isNull: "is null"
        case .isNotNull: "isn’t null"
        case .exists: "exists"
        case .doesNotExist: "doesn’t exist"
        case .isOneOf: "is one of"
        case .isNotOneOf: "isn’t one of"
        case .containsAll: "array contains all of"
        case .greaterThan: "is greater than"
        case .greaterThanOrEqual: "is at least"
        case .lessThan: "is less than"
        case .lessThanOrEqual: "is at most"
        case .between: "is between (≤ … ≤)"
        case .betweenExclusive: "is between (< … <)"
        case .betweenFromInclusive: "is between (≤ … <)"
        case .betweenToInclusive: "is between (< … ≤)"
        case .hasType: "has type"
        case .doesNotHaveType: "doesn’t have type"
        case .matchesRegex: "matches regex"
        case .arraySize: "has array size"
        case .textSearch: "text index search"
        case .custom: "(custom)"
        }
    }

    /// The operator button's short form: "=", "≠", ">", "≤ … <", "contains"…
    public var shortTitle: String {
        switch self {
        case .equals: "="
        case .notEquals: "≠"
        case .greaterThan: ">"
        case .greaterThanOrEqual: "≥"
        case .lessThan: "<"
        case .lessThanOrEqual: "≤"
        case .between: "≤ … ≤"
        case .betweenExclusive: "< … <"
        case .betweenFromInclusive: "≤ … <"
        case .betweenToInclusive: "< … ≤"
        default: title
        }
    }

    /// The query operator it becomes, for tooltips: "$gt", "$in", "$regex"…
    public var queryOperator: String {
        switch self {
        case .equals, .isNull: "$eq"
        case .notEquals, .isNotNull: "$ne"
        case .greaterThan: "$gt"
        case .greaterThanOrEqual: "$gte"
        case .lessThan: "$lt"
        case .lessThanOrEqual: "$lte"
        case .between: "$gte and $lte"
        case .betweenExclusive: "$gt and $lt"
        case .betweenFromInclusive: "$gte and $lt"
        case .betweenToInclusive: "$gt and $lte"
        case .isOneOf: "$in"
        case .isNotOneOf: "$nin"
        case .containsAll: "$all"
        case .exists, .doesNotExist: "$exists"
        case .contains, .beginsWith, .endsWith, .matchesRegex: "$regex"
        case .doesNotContain, .doesNotBeginWith, .doesNotEndWith, .doesNotHaveType: "$not"
        case .hasType: "$type"
        case .arraySize: "$size"
        case .textSearch: "$text"
        case .custom: "as written"
        }
    }

    /// Whether it compares with a value: every operator but the "exists" and "null" ones.
    public var takesValue: Bool {
        switch self {
        case .exists, .doesNotExist, .isNull, .isNotNull: false
        default: true
        }
    }

    /// Whether its value is a list.
    public var takesList: Bool {
        switch self {
        case .isOneOf, .isNotOneOf, .containsAll: true
        default: false
        }
    }

    /// Whether its value is a range: two values, from and to.
    public var takesRange: Bool {
        switch self {
        case .between, .betweenExclusive, .betweenFromInclusive, .betweenToInclusive: true
        default: false
        }
    }

    /// Whether its value is text it searches for.
    public var takesText: Bool {
        switch self {
        case .contains, .doesNotContain, .beginsWith, .doesNotBeginWith, .endsWith, .doesNotEndWith, .textSearch: true
        default: false
        }
    }

    /// Whether its value is a type.
    public var takesType: Bool { self == .hasType || self == .doesNotHaveType }

    /// The operator menu's sections, in order. (Custom is never picked: it's what the query bar had.)
    public static let menuSections: [[ConditionOperator]] = [
        [.equals, .notEquals],
        [.contains, .doesNotContain, .beginsWith, .doesNotBeginWith, .endsWith, .doesNotEndWith, .matchesRegex],
        [.isNull, .isNotNull, .exists, .doesNotExist],
        [.isOneOf, .isNotOneOf, .containsAll, .arraySize],
        [.greaterThan, .greaterThanOrEqual, .lessThan, .lessThanOrEqual],
        [.between, .betweenExclusive, .betweenFromInclusive, .betweenToInclusive],
        [.hasType, .doesNotHaveType],
        [.textSearch],
    ]
}

// MARK: - Projection and sort

/// A field the results show (or hide), or a projection written in the query bar the builder has no row for
/// (`$slice`, `$elemMatch`, an expression).
public struct ProjectionField: Hashable, Sendable, Codable, Identifiable {
    public var id: UUID
    public var field: String
    /// Shown (1) or hidden (0).
    public var include: Bool
    /// The value as written, when it isn't a plain show or hide.
    public var custom: BSONValue?
    public var isEnabled: Bool

    public init(id: UUID = UUID(), field: String, include: Bool = true, custom: BSONValue? = nil, isEnabled: Bool = true) {
        self.id = id
        self.field = field
        self.include = include
        self.custom = custom
        self.isEnabled = isEnabled
    }

    var projectionValue: BSONValue { custom ?? .int32(include ? 1 : 0) }

    private enum CodingKeys: String, CodingKey {
        case id, field, include, custom, isEnabled
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        field = try container.decode(String.self, forKey: .field)
        include = try container.decodeIfPresent(Bool.self, forKey: .include) ?? true
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        custom = try container.decodeIfPresent(String.self, forKey: .custom).flatMap { try? ExtendedJSON.parseStoredDocument($0)["v"] }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(field, forKey: .field)
        try container.encode(include, forKey: .include)
        try container.encode(isEnabled, forKey: .isEnabled)
        try container.encodeIfPresent(custom.map { ExtendedJSON.canonicalString(["v": $0]) }, forKey: .custom)
    }
}

/// A field the results are sorted by, or a sort written in the query bar the builder has no row for
/// (`{ $meta: "textScore" }`).
public struct SortField: Hashable, Sendable, Codable, Identifiable {
    public var id: UUID
    public var field: String
    public var ascending: Bool
    public var custom: BSONValue?
    public var isEnabled: Bool

    public init(id: UUID = UUID(), field: String, ascending: Bool = true, custom: BSONValue? = nil, isEnabled: Bool = true) {
        self.id = id
        self.field = field
        self.ascending = ascending
        self.custom = custom
        self.isEnabled = isEnabled
    }

    var sortValue: BSONValue { custom ?? .int32(ascending ? 1 : -1) }

    private enum CodingKeys: String, CodingKey {
        case id, field, ascending, custom, isEnabled
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        field = try container.decode(String.self, forKey: .field)
        ascending = try container.decodeIfPresent(Bool.self, forKey: .ascending) ?? true
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        custom = try container.decodeIfPresent(String.self, forKey: .custom).flatMap { try? ExtendedJSON.parseStoredDocument($0)["v"] }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(field, forKey: .field)
        try container.encode(ascending, forKey: .ascending)
        try container.encode(isEnabled, forKey: .isEnabled)
        try container.encodeIfPresent(custom.map { ExtendedJSON.canonicalString(["v": $0]) }, forKey: .custom)
    }
}
