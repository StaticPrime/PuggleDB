import Foundation

// MARK: Editing the clause tree

extension RedisQueryBuilder {
    /// The clause or group with this ID.
    public func item(_ id: UUID) -> RedisQueryBuilderItem? {
        if root.id == id { return .group(root) }
        return root.findItem(id)
    }

    /// The clause with this ID.
    public func clause(_ id: UUID) -> RedisQueryBuilderClause? { item(id)?.clause }

    /// The group with this ID (the root’s too).
    public func group(_ id: UUID) -> RedisQueryBuilderGroup? { item(id)?.group }

    /// The group holding the item with this ID, and the item’s position in it; nil for the root and unknown IDs.
    public func location(of id: UUID) -> (group: UUID, index: Int)? {
        root.findLocation(of: id)
    }

    /// The condition a new clause on a field starts with: words for TEXT (and for text without a field), no values
    /// for TAG, an unbounded range for NUMERIC, no point yet for GEO, WITHIN for GEOSHAPE, a vector range for VECTOR.
    public static func defaultCondition(for field: RedisQueryBuilderField?) -> RedisQueryBuilderCondition {
        guard let field else { return .text(RedisQueryBuilderTextMatch()) }
        switch field.type {
        case .text: return .text(RedisQueryBuilderTextMatch())
        case .tag: return .tag(RedisQueryBuilderTagMatch())
        case .numeric: return .numeric(RedisQueryBuilderRange())
        case .geo: return .geo(RedisQueryBuilderGeoRadius())
        case .geoShape: return .geoShape(RedisQueryBuilderGeoShape())
        case .vector:
            return .vectorRange(RedisQueryBuilderVectorRange(vector: RedisQueryBuilderVector(dataType: field.vector?.dataType ?? .float32,
                                                                                             dimensions: field.vector?.dimensions)))
        }
    }

    /// Adds a clause for a field (nil: text in every TEXT field) to a group (the root by default), at the end or at
    /// `index`, starting with the field’s default condition. Returns its ID.
    @discardableResult
    public mutating func addClause(for field: RedisQueryBuilderField?, to groupID: UUID? = nil, at index: Int? = nil) -> UUID {
        let clause = RedisQueryBuilderClause(field: field?.name, condition: Self.defaultCondition(for: field))
        insert(.clause(clause), into: groupID, at: index)
        return clause.id
    }

    /// Adds a clause as it is. Returns its ID.
    @discardableResult
    public mutating func add(_ clause: RedisQueryBuilderClause, to groupID: UUID? = nil, at index: Int? = nil) -> UUID {
        insert(.clause(clause), into: groupID, at: index)
        return clause.id
    }

    /// Adds an empty group. Returns its ID.
    @discardableResult
    public mutating func addGroup(_ match: RedisQueryBuilderGroup.Match = .all, to groupID: UUID? = nil, at index: Int? = nil) -> UUID {
        let group = RedisQueryBuilderGroup(match: match)
        insert(.group(group), into: groupID, at: index)
        return group.id
    }

    /// Adds what a field dropped on the canvas makes: a vector search for a VECTOR field when there’s none yet (its
    /// KNN filters the clause tree), else a clause. Returns the new clause’s ID, or nil when it made the vector search.
    @discardableResult
    public mutating func drop(_ field: RedisQueryBuilderField, into groupID: UUID? = nil, at index: Int? = nil) -> UUID? {
        if field.type == .vector, vectorSearch == nil {
            setVectorSearch(field: field)
            return nil
        }
        return addClause(for: field, to: groupID, at: index)
    }

    /// Removes a clause or group (with everything in it). The root can’t be removed; removing it empties it.
    public mutating func remove(_ id: UUID) {
        if id == root.id {
            root.items = []
            return
        }
        _ = root.removeItem(id)
    }

    /// Moves a clause or group into a group, at an index counted before the move (as drag and drop gives it). A group
    /// can’t move into itself or a group inside it.
    public mutating func move(_ id: UUID, to groupID: UUID, at index: Int) {
        guard id != root.id, let item = item(id), root.findGroup(groupID) != nil else { return }
        if case .group(let group) = item, group.findGroup(groupID) != nil { return }
        var target = index
        if let location = location(of: id), location.group == groupID, location.index < index { target -= 1 }
        guard let removed = root.removeItem(id) else { return }
        insert(removed, into: groupID, at: target)
    }

    /// Moves an item one place up in its group (the keyboard’s Move Up).
    public mutating func moveUp(_ id: UUID) {
        guard let location = location(of: id), location.index > 0 else { return }
        root.updateGroup(location.group) { $0.items.swapAt(location.index, location.index - 1) }
    }

    /// Moves an item one place down in its group (the keyboard’s Move Down).
    public mutating func moveDown(_ id: UUID) {
        guard let location = location(of: id) else { return }
        root.updateGroup(location.group) { group in
            guard location.index + 1 < group.items.count else { return }
            group.items.swapAt(location.index, location.index + 1)
        }
    }

    /// Puts items in a new group (Group Selected Clauses), at the place of the first of them in reading order; the
    /// root and items inside a group that’s also selected are left where they are. Returns the new group’s ID, or nil
    /// when nothing could be grouped.
    @discardableResult
    public mutating func groupItems(_ ids: [UUID], match: RedisQueryBuilderGroup.Match = .all) -> UUID? {
        let order = root.readingOrder()
        let selected = Set(ids)
        let candidates = order.filter { selected.contains($0) && $0 != root.id }
        let chosen = candidates.filter { id in !candidates.contains { other in other != id && (group(other)?.findItem(id) != nil) } }
        guard let first = chosen.first, let place = location(of: first) else { return nil }
        let items = chosen.compactMap { item($0) }
        let anchor = UUID()
        root.updateGroup(place.group) { $0.items.insert(.clause(RedisQueryBuilderClause(id: anchor, field: nil, condition: .missing)), at: place.index) }
        for id in chosen { _ = root.removeItem(id) }
        let group = RedisQueryBuilderGroup(match: match, items: items)
        guard let anchorPlace = location(of: anchor) else { return nil }
        root.updateGroup(anchorPlace.group) { $0.items[anchorPlace.index] = .group(group) }
        return group.id
    }

    /// Wraps an item and the one it was dropped on the edge of in a new group, where the target was: the target
    /// first, the dropped item before or after it. Returns the new group’s ID.
    @discardableResult
    public mutating func wrap(_ id: UUID, with targetID: UUID, before: Bool = false, match: RedisQueryBuilderGroup.Match = .all) -> UUID? {
        guard id != targetID, id != root.id, targetID != root.id, let dropped = item(id), item(targetID) != nil else { return nil }
        if case .group(let group) = dropped, group.findItem(targetID) != nil { return nil }
        _ = root.removeItem(id)
        guard let place = location(of: targetID), let target = item(targetID) else { return nil }
        let group = RedisQueryBuilderGroup(match: match, items: before ? [dropped, target] : [target, dropped])
        root.updateGroup(place.group) { $0.items[place.index] = .group(group) }
        return group.id
    }

    /// Replaces a group with its items, in its place (Ungroup). The root can’t be ungrouped.
    public mutating func ungroup(_ id: UUID) {
        guard id != root.id, let group = group(id), let place = location(of: id) else { return }
        root.updateGroup(place.group) { parent in
            parent.items.remove(at: place.index)
            parent.items.insert(contentsOf: group.items, at: place.index)
        }
    }

    /// Copies a clause or group (with new IDs) right after it. Returns the copy’s ID.
    @discardableResult
    public mutating func duplicate(_ id: UUID) -> UUID? {
        guard id != root.id, let item = item(id), let place = location(of: id) else { return nil }
        let copy = item.withNewIDs()
        root.updateGroup(place.group) { $0.items.insert(copy, at: place.index + 1) }
        return copy.id
    }

    /// Changes a clause in place.
    public mutating func updateClause(_ id: UUID, _ change: (inout RedisQueryBuilderClause) -> Void) {
        root.updateClause(id, change)
    }

    /// Changes a group (the root too) in place.
    public mutating func updateGroup(_ id: UUID, _ change: (inout RedisQueryBuilderGroup) -> Void) {
        root.updateGroup(id, change)
    }

    /// Sets the vector search to a VECTOR field, keeping its k, alias and vector when it was on a field of the same
    /// type and size.
    public mutating func setVectorSearch(field: RedisQueryBuilderField, k: Int? = nil) {
        let vector = RedisQueryBuilderVector(dataType: field.vector?.dataType ?? .float32, dimensions: field.vector?.dimensions)
        if var existing = vectorSearch {
            existing.field = field.name
            if existing.vector.dataType != vector.dataType || existing.vector.dimensions != vector.dimensions { existing.vector = vector }
            if let k { existing.k = k }
            vectorSearch = existing
        } else {
            vectorSearch = RedisQueryBuilderVectorSearch(field: field.name, k: k ?? 10, vector: vector)
        }
    }

    /// Removes every clause, the vector search and every step, keeping the index, the mode and the options.
    public mutating func clear() {
        root = RedisQueryBuilderGroup(id: root.id)
        vectorSearch = nil
        pipeline = []
    }

    private mutating func insert(_ item: RedisQueryBuilderItem, into groupID: UUID?, at index: Int?) {
        let target = groupID.flatMap { root.findGroup($0) != nil ? $0 : nil } ?? root.id
        root.updateGroup(target) { group in
            group.items.insert(item, at: min(max(0, index ?? group.items.count), group.items.count))
        }
    }
}

// MARK: Editing the pipeline

extension RedisQueryBuilder {
    /// Adds a pipeline step at the end or at `index`. Returns its ID.
    @discardableResult
    public mutating func addStep(_ operation: RedisAggregateOperation, at index: Int? = nil) -> UUID {
        let step = RedisAggregateStep(operation: operation)
        pipeline.insert(step, at: min(max(0, index ?? pipeline.count), pipeline.count))
        return step.id
    }

    /// Moves steps as a list’s drag and drop does (`onMove`): the steps at `offsets` go before `destination`, counted
    /// before the move.
    public mutating func moveSteps(fromOffsets offsets: IndexSet, toOffset destination: Int) {
        let moving = offsets.filter { $0 < pipeline.count }.map { pipeline[$0] }
        guard !moving.isEmpty else { return }
        let before = offsets.filter { $0 < destination }.count
        for offset in offsets.sorted(by: >) where offset < pipeline.count { pipeline.remove(at: offset) }
        pipeline.insert(contentsOf: moving, at: min(max(0, destination - before), pipeline.count))
    }

    /// Moves a step one place up or down.
    public mutating func moveStep(_ id: UUID, by delta: Int) {
        guard let index = pipeline.firstIndex(where: { $0.id == id }) else { return }
        let target = index + delta
        guard target >= 0, target < pipeline.count else { return }
        pipeline.swapAt(index, target)
    }

    /// Removes a pipeline step.
    public mutating func removeStep(_ id: UUID) {
        pipeline.removeAll { $0.id == id }
    }

    /// Changes a pipeline step in place.
    public mutating func updateStep(_ id: UUID, _ change: (inout RedisAggregateStep) -> Void) {
        guard let index = pipeline.firstIndex(where: { $0.id == id }) else { return }
        change(&pipeline[index])
    }

    /// Adds a reducer to a GROUPBY step. Returns its ID, or nil when the step isn’t a GROUPBY.
    @discardableResult
    public mutating func addReducer(_ reducer: RedisAggregateReducer, toStep id: UUID) -> UUID? {
        guard let index = pipeline.firstIndex(where: { $0.id == id }), case .groupBy(var group) = pipeline[index].operation else { return nil }
        group.reducers.append(reducer)
        pipeline[index].operation = .groupBy(group)
        return reducer.id
    }

    /// Removes a reducer from whichever GROUPBY has it.
    public mutating func removeReducer(_ id: UUID) {
        for index in pipeline.indices {
            guard case .groupBy(var group) = pipeline[index].operation, group.reducers.contains(where: { $0.id == id }) else { continue }
            group.reducers.removeAll { $0.id == id }
            pipeline[index].operation = .groupBy(group)
        }
    }

    /// Changes a reducer, in whichever GROUPBY has it.
    public mutating func updateReducer(_ id: UUID, _ change: (inout RedisAggregateReducer) -> Void) {
        for index in pipeline.indices {
            guard case .groupBy(var group) = pipeline[index].operation, let position = group.reducers.firstIndex(where: { $0.id == id }) else { continue }
            change(&group.reducers[position])
            pipeline[index].operation = .groupBy(group)
        }
    }

    /// The properties rows have after each step (before step `index`): the loaded and sortable fields at first,
    /// then whatever the steps produce. A GROUPBY leaves only its properties and its reducers’ names.
    public func properties(beforeStep index: Int, fields: [RedisQueryBuilderField]) -> [String] {
        var available = fields.filter(\.isSortable).map(\.name)
        if let vectorSearch, vectorSearch.isEnabled { available.append(vectorSearch.scoreName) }
        for step in pipeline.prefix(max(0, index)) where step.isEnabled {
            switch step.operation {
            case .load(let load):
                if load.all { available += fields.map(\.name) }
                available += load.fields.map { $0.alias.flatMap { $0.isEmpty ? nil : $0 } ?? $0.property }
            case .groupBy(let group):
                available = group.properties + group.reducers.compactMap { $0.alias.flatMap { $0.isEmpty ? nil : $0 } }
            case .apply(let apply):
                if !apply.alias.isEmpty { available.append(apply.alias) }
            case .filter, .sortBy, .limit:
                break
            }
        }
        var seen: Set<String> = []
        return available.filter { !$0.isEmpty && seen.insert($0).inserted }
    }
}

// MARK: Finding and changing items

extension RedisQueryBuilderGroup {
    func findGroup(_ id: UUID) -> RedisQueryBuilderGroup? {
        if self.id == id { return self }
        for case .group(let inner) in items {
            if let found = inner.findGroup(id) { return found }
        }
        return nil
    }

    func findItem(_ id: UUID) -> RedisQueryBuilderItem? {
        for item in items {
            if item.id == id { return item }
            if case .group(let inner) = item, let found = inner.findItem(id) { return found }
        }
        return nil
    }

    func findLocation(of id: UUID) -> (group: UUID, index: Int)? {
        for (index, item) in items.enumerated() {
            if item.id == id { return (self.id, index) }
            if case .group(let inner) = item, let found = inner.findLocation(of: id) { return found }
        }
        return nil
    }

    /// Every item’s ID in reading order (depth first), the group’s own first.
    func readingOrder() -> [UUID] {
        [id] + items.flatMap { item -> [UUID] in
            if case .group(let inner) = item { return inner.readingOrder() }
            return [item.id]
        }
    }

    /// Removes an item anywhere inside, and returns it.
    mutating func removeItem(_ id: UUID) -> RedisQueryBuilderItem? {
        if let index = items.firstIndex(where: { $0.id == id }) { return items.remove(at: index) }
        for index in items.indices {
            guard case .group(var inner) = items[index] else { continue }
            if let removed = inner.removeItem(id) {
                items[index] = .group(inner)
                return removed
            }
        }
        return nil
    }

    mutating func updateGroup(_ id: UUID, _ change: (inout RedisQueryBuilderGroup) -> Void) {
        if self.id == id {
            change(&self)
            return
        }
        for index in items.indices {
            guard case .group(var inner) = items[index], inner.findGroup(id) != nil else { continue }
            inner.updateGroup(id, change)
            items[index] = .group(inner)
            return
        }
    }

    mutating func updateClause(_ id: UUID, _ change: (inout RedisQueryBuilderClause) -> Void) {
        for index in items.indices {
            switch items[index] {
            case .clause(var clause) where clause.id == id:
                change(&clause)
                items[index] = .clause(clause)
                return
            case .group(var inner) where inner.findItem(id) != nil:
                inner.updateClause(id, change)
                items[index] = .group(inner)
                return
            default:
                continue
            }
        }
    }
}

extension RedisQueryBuilderItem {
    /// The item with new IDs throughout.
    func withNewIDs() -> RedisQueryBuilderItem {
        switch self {
        case .clause(var clause):
            clause.id = UUID()
            return .clause(clause)
        case .group(var group):
            group.id = UUID()
            group.items = group.items.map { $0.withNewIDs() }
            return .group(group)
        }
    }
}
