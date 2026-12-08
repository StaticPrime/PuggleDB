import Foundation

/// Runs expression trees against items as DynamoDB does: whether an item matches a condition, what a projection keeps,
/// and what an update makes of an item. The made-up account answers with it, the tests check it against DynamoDB
/// local, and the table tab uses it to show what an edit will do.
///
/// A condition on an attribute that isn't there is false, except `<>` (true) and `attribute_not_exists`. Comparisons
/// of different types are false, and only `=` and `<>` take sets, lists, maps, Booleans and nulls. Strings order by
/// their UTF-8 bytes, binary values by unsigned bytes, numbers by value.
public enum DynamoDBExpressionEvaluator {
    // MARK: Reading values

    /// The value at a path in an item; nil when any step is missing or isn't a map or list.
    public static func value(at path: DynamoDBAttributePath, in item: DynamoDBItem) -> DynamoDBValue? {
        var current: DynamoDBValue = .map(item)
        for element in path.elements {
            switch (element, current) {
            case (.name(let name), .map(let map)):
                guard let next = map[name] else { return nil }
                current = next
            case (.index(let index), .list(let list)):
                guard index >= 0, index < list.count else { return nil }
                current = list[index]
            default:
                return nil
            }
        }
        return current
    }

    /// An operand's value against an item: a path's value, a value, a size (a number), or nil when it has none.
    public static func operand(_ operand: DynamoDBOperand, in item: DynamoDBItem) -> DynamoDBValue? {
        switch operand {
        case .path(let path):
            return value(at: path, in: item)
        case .value(let value):
            return value
        case .size(let path):
            return value(at: path, in: item).flatMap(size).map { .number(DynamoDBNumber($0)) }
        case .ifNotExists(let path, let fallback):
            return value(at: path, in: item) ?? self.operand(fallback, in: item)
        case .listAppend(let first, let second):
            guard case .list(let head)? = self.operand(first, in: item), case .list(let tail)? = self.operand(second, in: item) else { return nil }
            return .list(head + tail)
        }
    }

    /// `size()`: a string's length in characters, a binary value's bytes, a set's, list's or map's elements; nil for
    /// numbers, Booleans and nulls.
    public static func size(_ value: DynamoDBValue) -> Int? {
        switch value {
        case .string(let string): string.utf16.count
        case .binary(let data): data.count
        case .stringSet(let set): set.count
        case .numberSet(let set): set.count
        case .binarySet(let set): set.count
        case .list(let list): list.count
        case .map(let map): map.count
        case .number, .bool, .null: nil
        }
    }

    // MARK: Conditions

    /// Whether the item matches the condition.
    public static func matches(_ condition: DynamoDBCondition, item: DynamoDBItem) -> Bool {
        switch condition {
        case .comparison(let left, let comparator, let right):
            let a = operand(left, in: item), b = operand(right, in: item)
            guard let a, let b else { return comparator == .notEqual }
            switch comparator {
            case .equal: return a == b
            case .notEqual: return a != b
            default:
                guard let order = DynamoDBValueText.compare(a, b) else { return false }
                switch comparator {
                case .less: return order == .orderedAscending
                case .lessOrEqual: return order != .orderedDescending
                case .greater: return order == .orderedDescending
                default: return order != .orderedAscending
                }
            }
        case .between(let target, let lower, let upper):
            guard let value = operand(target, in: item), let low = operand(lower, in: item), let high = operand(upper, in: item),
                  let fromLow = DynamoDBValueText.compare(value, low), let toHigh = DynamoDBValueText.compare(value, high) else { return false }
            return fromLow != .orderedAscending && toHigh != .orderedDescending
        case .in(let target, let list):
            guard let value = operand(target, in: item) else { return false }
            return list.contains { operand($0, in: item) == value }
        case .attributeExists(let path):
            return value(at: path, in: item) != nil
        case .attributeNotExists(let path):
            return value(at: path, in: item) == nil
        case .attributeType(let path, let type):
            guard let value = value(at: path, in: item), case .string(let name)? = operand(type, in: item) else { return false }
            return value.type.rawValue == name
        case .beginsWith(let target, let prefix):
            switch (operand(target, in: item), operand(prefix, in: item)) {
            case (.string(let string)?, .string(let start)?): return Array(string.utf8).starts(with: Array(start.utf8))
            case (.binary(let data)?, .binary(let start)?): return data.starts(with: start)
            default: return false
            }
        case .contains(let target, let element):
            guard let container = operand(target, in: item), let element = operand(element, in: item) else { return false }
            switch (container, element) {
            case (.string(let string), .string(let part)): return part.isEmpty || string.contains(part)
            case (.stringSet(let set), .string(let part)): return set.contains(part)
            case (.numberSet(let set), .number(let part)): return set.contains(part)
            case (.binarySet(let set), .binary(let part)): return set.contains(part)
            case (.list(let list), _): return list.contains(element)
            default: return false
            }
        case .and(let left, let right):
            return matches(left, item: item) && matches(right, item: item)
        case .or(let left, let right):
            return matches(left, item: item) || matches(right, item: item)
        case .not(let inner):
            return !matches(inner, item: item)
        }
    }

    // MARK: Projections

    /// What a projection keeps of an item: each path's value inside its parents, list elements as shorter lists in
    /// their order. Paths that aren't there are left out.
    public static func project(_ item: DynamoDBItem, _ projection: DynamoDBProjectionPaths) -> DynamoDBItem {
        var result = DynamoDBItem()
        // List positions kept per list path, so `a[2], a[0]` keeps both in the list's order.
        var picks: [DynamoDBAttributePath: [Int]] = [:]
        for path in projection.paths {
            guard let value = value(at: path, in: item) else { continue }
            result = merged(result, path: path, value: value, source: item, picks: &picks)
        }
        // Top-level attributes in the item's order.
        return DynamoDBItem(item.attributes.compactMap { attribute in result[attribute.name].map { DynamoDBAttribute(name: attribute.name, value: $0) } })
    }

    /// Puts `value` at `path` into `result`, building the parents from what `source` has around it.
    private static func merged(_ result: DynamoDBItem, path: DynamoDBAttributePath, value: DynamoDBValue, source: DynamoDBItem,
                               picks: inout [DynamoDBAttributePath: [Int]]) -> DynamoDBItem {
        guard case .map(let updated) = place(.map(result), elements: path.elements[...], prefix: DynamoDBAttributePath(path.attributeName),
                                             value: value, source: .map(source), picks: &picks, isRoot: true) else { return result }
        return updated
    }

    private static func place(_ current: DynamoDBValue?, elements: ArraySlice<DynamoDBAttributePath.Element>, prefix: DynamoDBAttributePath,
                              value: DynamoDBValue, source: DynamoDBValue, picks: inout [DynamoDBAttributePath: [Int]], isRoot: Bool) -> DynamoDBValue {
        guard let element = elements.first else { return value }
        let rest = elements.dropFirst()
        switch element {
        case .name(let name):
            guard case .map(let sourceMap) = source, let sourceChild = sourceMap[name] else { return current ?? source }
            var map: DynamoDBItem = if case .map(let existing)? = current { existing } else { DynamoDBItem() }
            let childPrefix = isRoot ? prefix : prefix.appending(name)
            map[name] = place(map[name], elements: rest, prefix: childPrefix, value: value, source: sourceChild, picks: &picks, isRoot: false)
            return .map(map)
        case .index(let index):
            guard case .list(let sourceList) = source, index < sourceList.count else { return current ?? source }
            var positions = picks[prefix] ?? []
            var kept: [Int: DynamoDBValue] = [:]
            if case .list(let existing)? = current {
                for (offset, position) in positions.enumerated() where offset < existing.count { kept[position] = existing[offset] }
            }
            if !positions.contains(index) { positions.append(index) }
            positions.sort()
            picks[prefix] = positions
            kept[index] = place(kept[index], elements: rest, prefix: prefix.appending(index: index), value: value, source: sourceList[index],
                                picks: &picks, isRoot: false)
            return .list(positions.compactMap { kept[$0] })
        }
    }

    // MARK: Updates

    /// The item after an update expression, every action read against the item as it was before. Throws DynamoDB's
    /// words when DynamoDB would refuse the update.
    public static func apply(_ update: DynamoDBUpdate, to item: DynamoDBItem) throws(DynamoDBValueError) -> DynamoDBItem {
        let before = item
        var result = item
        // Removals of list elements go last and from the highest position, so positions mean what they meant before.
        var removals: [DynamoDBAttributePath] = []
        for action in update.actions {
            switch action {
            case .set(let path, let setValue):
                let value = try evaluate(setValue, in: before)
                try assign(value, at: path, in: &result)
            case .remove(let path):
                removals.append(path)
            case .add(let path, let value):
                let current = self.value(at: path, in: before)
                switch (current, value) {
                case (nil, .number), (nil, .stringSet), (nil, .numberSet), (nil, .binarySet):
                    try assign(value, at: path, in: &result)
                case (.number(let a)?, .number(let b)):
                    try assign(.number(try sum(a, b, subtracting: false)), at: path, in: &result)
                case (.stringSet(let a)?, .stringSet(let b)):
                    try assign(.stringSet(a + b.filter { !a.contains($0) }), at: path, in: &result)
                case (.numberSet(let a)?, .numberSet(let b)):
                    try assign(.numberSet(a + b.filter { !a.contains($0) }), at: path, in: &result)
                case (.binarySet(let a)?, .binarySet(let b)):
                    try assign(.binarySet(a + b.filter { !a.contains($0) }), at: path, in: &result)
                default:
                    throw DynamoDBValueError("An operand in the update expression has an incorrect data type")
                }
            case .delete(let path, let value):
                let current = self.value(at: path, in: before)
                let remaining: DynamoDBValue?
                switch (current, value) {
                case (nil, .stringSet), (nil, .numberSet), (nil, .binarySet):
                    continue
                case (.stringSet(let a)?, .stringSet(let b)):
                    let kept = a.filter { !b.contains($0) }
                    remaining = kept.isEmpty ? nil : .stringSet(kept)
                case (.numberSet(let a)?, .numberSet(let b)):
                    let kept = a.filter { !b.contains($0) }
                    remaining = kept.isEmpty ? nil : .numberSet(kept)
                case (.binarySet(let a)?, .binarySet(let b)):
                    let kept = a.filter { !b.contains($0) }
                    remaining = kept.isEmpty ? nil : .binarySet(kept)
                default:
                    throw DynamoDBValueError("An operand in the update expression has an incorrect data type")
                }
                if let remaining {
                    try assign(remaining, at: path, in: &result)
                } else {
                    remove(at: path, in: &result)
                }
            }
        }
        let ordered = removals.sorted { left, right in
            if case .index(let a)? = left.elements.last, case .index(let b)? = right.elements.last { return a > b }
            return false
        }
        for path in ordered { remove(at: path, in: &result) }
        return result
    }

    /// A SET action's value against the item before the update.
    private static func evaluate(_ value: DynamoDBSetValue, in item: DynamoDBItem) throws(DynamoDBValueError) -> DynamoDBValue {
        func read(_ operand: DynamoDBOperand) throws(DynamoDBValueError) -> DynamoDBValue {
            if case .listAppend(let first, let second) = operand {
                let head = try read(first), tail = try read(second)
                guard case .list(let a) = head, case .list(let b) = tail else {
                    throw DynamoDBValueError("An operand in the update expression has an incorrect data type")
                }
                return .list(a + b)
            }
            if case .ifNotExists(let path, let fallback) = operand {
                if let found = self.value(at: path, in: item) { return found }
                return try read(fallback)
            }
            guard let found = self.operand(operand, in: item) else {
                throw DynamoDBValueError("The provided expression refers to an attribute that does not exist in the item")
            }
            return found
        }
        switch value {
        case .operand(let operand):
            return try read(operand)
        case .plus(let left, let right), .minus(let left, let right):
            guard case .number(let a) = try read(left), case .number(let b) = try read(right) else {
                throw DynamoDBValueError("An operand in the update expression has an incorrect data type")
            }
            if case .minus = value { return .number(try sum(a, b, subtracting: true)) }
            return .number(try sum(a, b, subtracting: false))
        }
    }

    /// `a + b` or `a - b`, exactly while the result fits 38 digits.
    private static func sum(_ a: DynamoDBNumber, _ b: DynamoDBNumber, subtracting: Bool) throws(DynamoDBValueError) -> DynamoDBNumber {
        guard let x = a.decimalValue, let y = b.decimalValue else {
            throw DynamoDBValueError("Number overflow. Attempting to store a number with magnitude larger than supported range")
        }
        let total = subtracting ? x - y : x + y
        guard let number = DynamoDBNumber(NSDecimalNumber(decimal: total).stringValue), number.problem == nil else {
            throw DynamoDBValueError("Number overflow. Attempting to store a number with magnitude larger than supported range")
        }
        return number
    }

    /// Sets the value at a path: the parents must be there; a list position past the end appends.
    public static func assign(_ value: DynamoDBValue, at path: DynamoDBAttributePath, in item: inout DynamoDBItem) throws(DynamoDBValueError) {
        var root = DynamoDBValue.map(item)
        try assign(value, elements: path.elements[...], in: &root)
        if case .map(let map) = root { item = map }
    }

    private static func assign(_ value: DynamoDBValue, elements: ArraySlice<DynamoDBAttributePath.Element>,
                               in current: inout DynamoDBValue) throws(DynamoDBValueError) {
        guard let element = elements.first else {
            current = value
            return
        }
        let rest = elements.dropFirst()
        switch (element, current) {
        case (.name(let name), .map(var map)):
            if rest.isEmpty {
                map[name] = value
            } else {
                guard var child = map[name] else {
                    throw DynamoDBValueError("The document path provided in the update expression is invalid for update")
                }
                try assign(value, elements: rest, in: &child)
                map[name] = child
            }
            current = .map(map)
        case (.index(let index), .list(var list)):
            if index < list.count {
                if rest.isEmpty {
                    list[index] = value
                } else {
                    var child = list[index]
                    try assign(value, elements: rest, in: &child)
                    list[index] = child
                }
            } else {
                guard rest.isEmpty else {
                    throw DynamoDBValueError("The document path provided in the update expression is invalid for update")
                }
                list.append(value)
            }
            current = .list(list)
        default:
            throw DynamoDBValueError("The document path provided in the update expression is invalid for update")
        }
    }

    /// Removes the value at a path, when it's there.
    public static func remove(at path: DynamoDBAttributePath, in item: inout DynamoDBItem) {
        var root = DynamoDBValue.map(item)
        remove(elements: path.elements[...], in: &root)
        if case .map(let map) = root { item = map }
    }

    private static func remove(elements: ArraySlice<DynamoDBAttributePath.Element>, in current: inout DynamoDBValue) {
        guard let element = elements.first else { return }
        let rest = elements.dropFirst()
        switch (element, current) {
        case (.name(let name), .map(var map)):
            if rest.isEmpty {
                map[name] = nil
            } else if var child = map[name] {
                remove(elements: rest, in: &child)
                map[name] = child
            }
            current = .map(map)
        case (.index(let index), .list(var list)) where index < list.count:
            if rest.isEmpty {
                list.remove(at: index)
            } else {
                var child = list[index]
                remove(elements: rest, in: &child)
                list[index] = child
            }
            current = .list(list)
        default:
            return
        }
    }
}
