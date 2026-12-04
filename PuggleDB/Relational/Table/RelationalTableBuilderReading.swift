import Foundation
import PuggleDBKit

/// A dialect that reads the filter bar’s WHERE and ORDER BY back into a builder itself, keeping the builder’s rows
/// where the text still says the same thing (SQL Server’s does). Table tabs use it when their dialect has it, and
/// `RelationalTableBuilderReader`’s own reading otherwise.
nonisolated protocol RelationalTableBuilderReading {
    /// The builder for the filter bar’s text, keeping `builder`’s rows (their IDs, their own way of saying it, and the
    /// rows that write nothing among their neighbors) where the text still says the same.
    func reading(_ builder: RelationalQueryBuilder, whereClause: String, orderBy: String) -> RelationalQueryBuilder
    /// The same, knowing the columns’ types by name, for a dialect that reads some text by a column’s type (MySQL reads
    /// `HEX(column) LIKE …` as a binary column’s row only on a binary column).
    func reading(_ builder: RelationalQueryBuilder, whereClause: String, orderBy: String, types: RelationalColumnTypes) -> RelationalQueryBuilder
}

nonisolated extension RelationalTableBuilderReading {
    /// A dialect whose reading doesn’t depend on the columns’ types reads without them.
    func reading(_ builder: RelationalQueryBuilder, whereClause: String, orderBy: String, types: RelationalColumnTypes) -> RelationalQueryBuilder {
        reading(builder, whereClause: whereClause, orderBy: orderBy)
    }
}

/// Reads a table tab’s filter bar back into its visual query builder, through any SQL kind’s dialect.
///
/// A row that writes the same SQL as before stays as it was (its ID, so a value being typed into keeps its field), a
/// row that changed keeps the ID of the one it replaced, and rows that write nothing (switched off, incomplete, empty
/// groups) stay where they were among their neighbors. A section that’s switched off isn’t in the text, so it stays as
/// it is.
nonisolated enum RelationalTableBuilderReader {
    /// The builder for the filter bar’s WHERE and ORDER BY text, keeping `builder`’s rows where they still say the same.
    /// `types` are the columns’ types, by name: two rows say the same when the dialect writes them the same for them.
    static func reading(_ builder: RelationalQueryBuilder, whereClause: String, orderBy: String, using dialect: any RelationalQueryWriting,
                        types: RelationalColumnTypes = [:]) -> RelationalQueryBuilder {
        if let own = dialect as? any RelationalTableBuilderReading {
            return own.reading(builder, whereClause: whereClause, orderBy: orderBy, types: types)
        }
        var read = builder
        if builder.isWhereEnabled {
            var fresh = dialect.readConditions(whereClause)
            // A NOT (…) written for a none root reads back as a group of its own.
            if builder.root.match == .none, fresh.items.count == 1, case .group(let only) = fresh.items[0], only.match == .none {
                fresh = RelationalConditionGroup(match: .none, items: only.items)
            }
            read.root = adopting(fresh, from: builder.root, using: dialect, types: types)
            read.root.isEnabled = builder.root.isEnabled
        }
        if builder.isSortEnabled {
            read.sort = adopting(dialect.readSort(orderBy), from: builder.sort, using: dialect)
        }
        return read
    }

    /// What an item writes, with its white space evened out, for telling whether two rows say the same; nil for one that
    /// writes nothing.
    private static func written(_ item: RelationalConditionItem, using dialect: any RelationalQueryWriting, types: RelationalColumnTypes) -> String? {
        let text = dialect.whereClause(RelationalConditionGroup(items: [item]), types: types)
        let normalized = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return normalized.isEmpty ? nil : normalized
    }

    /// Sort columns read from text: the ones that write the same as before stay as they were, and one on a column sorted
    /// before keeps its ID.
    private static func adopting(_ fresh: [RelationalSortColumn], from old: [RelationalSortColumn],
                                 using dialect: any RelationalQueryWriting) -> [RelationalSortColumn] {
        var unused = old
        return fresh.map { item in
            let text = dialect.orderByClause([item])
            if let index = unused.firstIndex(where: { dialect.orderByClause([$0]) == text }) {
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

    /// A group read from text, with `old`’s rows kept where they say the same thing.
    private static func adopting(_ fresh: RelationalConditionGroup, from old: RelationalConditionGroup,
                                 using dialect: any RelationalQueryWriting, types: RelationalColumnTypes) -> RelationalConditionGroup {
        var result = fresh
        result.id = old.id
        // With one item, all and any say the same.
        if result.items.count <= 1, old.match != .none, result.match != .none { result.match = old.match }
        let oldTexts = old.items.map { written($0, using: dialect, types: types) }
        let writing = old.items.indices.filter { oldTexts[$0] != nil }
        let freshTexts = result.items.map { written($0, using: dialect, types: types) ?? "" }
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
                    result.items[gapFresh] = .group(adopting(group, from: replaced, using: dialect, types: types))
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
