import Foundation

/// Reads the filter bar’s MySQL back into a builder that already has rows, keeping the rows that say the same thing: a
/// row that writes the same SQL stays as it was (its ID, and its own way of saying it: a value typed as `5` stays a value
/// though the text could be read either way), a row that changed keeps the ID of the one it replaced, and rows that write
/// nothing (switched off, incomplete, empty groups) stay where they were among their neighbors. A section that’s switched
/// off isn’t in the text, so it stays as it is.
enum MySQLBuilderReading {
    /// The builder for the filter bar’s WHERE and ORDER BY text, keeping `builder`’s rows where they still say the same;
    /// `types` are the columns’ types by name.
    static func reading(_ builder: RelationalQueryBuilder, whereClause: String, orderBy: String, mode: MySQLBuilderTokens.Mode,
                        types: RelationalColumnTypes = [:]) -> RelationalQueryBuilder {
        var read = builder
        if builder.isWhereEnabled {
            var fresh = MySQLConditionReader.root(from: whereClause, mode: mode, types: types)
            // A NOT (…) written for a none root reads back as a group of its own.
            if builder.root.match == .none, fresh.items.count == 1, case .group(let only) = fresh.items[0], only.match == .none {
                fresh = RelationalConditionGroup(match: .none, items: only.items)
            }
            read.root = adopting(fresh, from: builder.root, mode: mode, types: types)
            read.root.isEnabled = builder.root.isEnabled
        }
        if builder.isSortEnabled {
            read.sort = adopting(MySQLConditionReader.sort(from: orderBy, mode: mode), from: builder.sort, mode: mode)
        }
        return read
    }

    /// Sort columns read from text: the ones that write the same as before stay as they were, and one on a column sorted
    /// before keeps its ID.
    private static func adopting(_ fresh: [RelationalSortColumn], from old: [RelationalSortColumn], mode: MySQLBuilderTokens.Mode) -> [RelationalSortColumn] {
        let writer = MySQLConditionWriter.canonical(mode: mode)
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

    /// A group read from text, with `old`’s rows kept where they say the same thing by the columns’ `types`.
    static func adopting(_ fresh: RelationalConditionGroup, from old: RelationalConditionGroup, mode: MySQLBuilderTokens.Mode,
                         types: RelationalColumnTypes = [:]) -> RelationalConditionGroup {
        let writer = MySQLConditionWriter.canonical(mode: mode, types: types)
        func text(_ item: RelationalConditionItem) -> String? {
            writer.write(item).map { MySQLConditionWriter.normalized($0, mode: mode) }
        }
        var result = fresh
        result.id = old.id
        // With one item, all and any say the same.
        if result.items.count <= 1, old.match != .none, result.match != .none { result.match = old.match }
        let oldTexts = old.items.map(text)
        let writing = old.items.indices.filter { oldTexts[$0] != nil }
        let freshTexts = result.items.map { text($0) ?? "" }
        let pairs = commonSubsequence(freshTexts, writing.map { oldTexts[$0] ?? "" })
        var freshForOld: [Int: Int] = [:]
        for (freshIndex, index) in pairs {
            freshForOld[writing[index]] = freshIndex
            result.items[freshIndex] = old.items[writing[index]]
        }
        // Between two rows that stayed, the rows that changed take over the ones they replaced, in order.
        var previous = (fresh: -1, old: -1)
        for (freshIndex, index) in pairs + [(result.items.count, writing.count)] {
            let freshGap = Array((previous.fresh + 1)..<freshIndex)
            let oldGap = Array((previous.old + 1)..<index).map { writing[$0] }
            for (gapFresh, gapOld) in zip(freshGap, oldGap) {
                switch (result.items[gapFresh], old.items[gapOld]) {
                case (.condition(var condition), .condition(let replaced)):
                    condition.id = replaced.id
                    result.items[gapFresh] = .condition(condition)
                    freshForOld[gapOld] = gapFresh
                case (.group(let group), .group(let replaced)):
                    result.items[gapFresh] = .group(adopting(group, from: replaced, mode: mode, types: types))
                    freshForOld[gapOld] = gapFresh
                default:
                    break
                }
            }
            previous = (freshIndex, index)
        }
        // Rows that write nothing go back after the row they followed.
        var after: [Int: [RelationalConditionItem]] = [:]
        var lastFresh = -1
        for index in old.items.indices {
            if let freshIndex = freshForOld[index] {
                lastFresh = freshIndex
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
