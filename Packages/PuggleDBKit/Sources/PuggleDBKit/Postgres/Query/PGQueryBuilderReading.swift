import Foundation

// MARK: Reading the filter bar

extension PGQueryBuilder {
    /// The rows the text reads as, with this builder's rows kept where they say the same thing: a row that writes
    /// the same SQL stays as it was (its ID, and its own way of saying it: LIKE 'x%' typed as a pattern stays a
    /// pattern), a row that changed keeps the ID of the one it replaced, and rows that write nothing (switched off,
    /// incomplete, empty groups) stay where they were among their neighbors. A section that's switched off isn't in
    /// the text, so it stays as it is.
    func readingText(whereClause: String, orderBy: String) -> PGQueryBuilder {
        var read = self
        if isWhereEnabled {
            var fresh = PGConditionParser.root(from: whereClause)
            // A NOT (…) written for a "none" root reads back as a group of its own.
            if root.match == .none, fresh.items.count == 1, case .group(let only) = fresh.items[0], only.match == .none {
                fresh = PGConditionGroup(match: .none, items: only.items)
            }
            read.root = fresh.adopting(root)
            read.root.isEnabled = root.isEnabled
        }
        if isSortEnabled {
            read.sort = Self.adopting(PGConditionParser.sort(from: orderBy), from: sort)
        }
        return read
    }

    /// Sort columns read from text: the ones that write the same as before stay as they were, and one on a column
    /// sorted before keeps its ID.
    private static func adopting(_ fresh: [PGSortColumn], from old: [PGSortColumn]) -> [PGSortColumn] {
        let writer = PGConditionWriter(types: [:])
        var unused = old
        return fresh.map { item in
            let written = writer.orderBy([item])
            if let index = unused.firstIndex(where: { writer.orderBy([$0]) == written }) {
                return unused.remove(at: index)
            }
            var item = item
            if let index = unused.firstIndex(where: { $0.column == item.column }) {
                item.id = unused[index].id
                unused.remove(at: index)
            }
            return item
        }
    }
}

extension PGConditionGroup {
    /// This group (read from text) with `old`'s rows kept where they say the same thing.
    func adopting(_ old: PGConditionGroup) -> PGConditionGroup {
        let writer = PGConditionWriter.canonical
        var result = self
        result.id = old.id
        // With one item, all and any say the same.
        if result.items.count <= 1, old.match != .none, result.match != .none { result.match = old.match }
        let oldTexts = old.items.map { writer.write($0).map(PGConditionWriter.normalized) }
        let writing = old.items.indices.filter { oldTexts[$0] != nil }
        let freshTexts = result.items.map { writer.write($0).map(PGConditionWriter.normalized) ?? "" }
        let pairs = Self.commonSubsequence(freshTexts, writing.map { oldTexts[$0] ?? "" })
        var freshForOld: [Int: Int] = [:]
        for (fresh, index) in pairs {
            freshForOld[writing[index]] = fresh
            result.items[fresh] = old.items[writing[index]]
        }
        // Between two rows that stayed, the rows that changed take over the ones they replaced, in order.
        var previous = (fresh: -1, old: -1)
        for (fresh, index) in pairs + [(result.items.count, writing.count)] {
            let freshGap = Array((previous.fresh + 1)..<fresh)
            let oldGap = Array((previous.old + 1)..<index).map { writing[$0] }
            for (freshIndex, oldIndex) in zip(freshGap, oldGap) {
                switch (result.items[freshIndex], old.items[oldIndex]) {
                case (.condition(var condition), .condition(let replaced)):
                    condition.id = replaced.id
                    result.items[freshIndex] = .condition(condition)
                    freshForOld[oldIndex] = freshIndex
                case (.group(let group), .group(let replaced)):
                    result.items[freshIndex] = .group(group.adopting(replaced))
                    freshForOld[oldIndex] = freshIndex
                default:
                    break
                }
            }
            previous = (fresh, index)
        }
        // Rows that write nothing go back after the row they followed.
        var after: [Int: [PGConditionItem]] = [:]
        var lastFresh = -1
        for index in old.items.indices {
            if let fresh = freshForOld[index] {
                lastFresh = fresh
            } else if oldTexts[index] == nil {
                after[lastFresh, default: []].append(old.items[index])
            }
        }
        var items = after[-1] ?? []
        for index in result.items.indices {
            items.append(result.items[index])
            items += after[index] ?? []
        }
        result.items = items
        return result
    }

    /// The longest run of equal elements the two share in order, as pairs of positions.
    private static func commonSubsequence(_ left: [String], _ right: [String]) -> [(Int, Int)] {
        guard !left.isEmpty, !right.isEmpty else { return [] }
        var lengths = Array(repeating: Array(repeating: 0, count: right.count + 1), count: left.count + 1)
        for i in stride(from: left.count - 1, through: 0, by: -1) {
            for j in stride(from: right.count - 1, through: 0, by: -1) {
                lengths[i][j] = left[i] == right[j] ? lengths[i + 1][j + 1] + 1 : max(lengths[i + 1][j], lengths[i][j + 1])
            }
        }
        var pairs: [(Int, Int)] = []
        var i = 0
        var j = 0
        while i < left.count, j < right.count {
            if left[i] == right[j] {
                pairs.append((i, j))
                i += 1
                j += 1
            } else if lengths[i + 1][j] >= lengths[i][j + 1] {
                i += 1
            } else {
                j += 1
            }
        }
        return pairs
    }
}
