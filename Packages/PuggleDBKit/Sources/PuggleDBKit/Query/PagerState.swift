import Foundation

/// How many results the query has. The count runs next to the page on its own connection, so
/// the page never waits for it.
public enum ResultCount: Hashable, Sendable {
    case counting
    /// Results inside the user's skip and limit.
    case known(Int)
    /// The count timed out or failed: the readout says "of many" and Last is disabled.
    case unavailable
}

/// The pager under the results: what's enabled and what the readout
/// says. The UI draws it and doesn't decide anything.
public struct PagerState: Hashable, Sendable {
    public var pagination: Pagination
    /// The user's limit, which the pages never pass.
    public var limit: Int?
    public var documentsOnPage: Int
    public var count: ResultCount
    public var isRunning: Bool
    public var hasFailed: Bool

    public init(
        pagination: Pagination,
        limit: Int? = nil,
        documentsOnPage: Int,
        count: ResultCount,
        isRunning: Bool = false,
        hasFailed: Bool = false
    ) {
        self.pagination = pagination
        self.limit = limit
        self.documentsOnPage = documentsOnPage
        self.count = count
        self.isRunning = isRunning
        self.hasFailed = hasFailed
    }

    private var isNavigable: Bool { !isRunning && !hasFailed }

    /// The last page's index, when the count is known.
    public var lastPageIndex: Int? {
        guard case .known(let total) = count else { return nil }
        return Pagination.pageCount(total: total, pageSize: pagination.pageSize) - 1
    }

    public var canGoToFirst: Bool { isNavigable && pagination.pageIndex > 0 }
    public var canGoToPrevious: Bool { canGoToFirst }

    /// With a count, whether a later page exists; without one, whether this page came back full
    /// and the user's limit leaves room for another.
    public var canGoToNext: Bool {
        guard isNavigable else { return false }
        if let lastPageIndex { return pagination.pageIndex < lastPageIndex }
        var next = pagination
        next.pageIndex += 1
        return documentsOnPage >= pagination.pageSize && !next.window(skip: 0, limit: limit).isEmpty
    }

    /// Needs the count: with "of many" there's no last page to go to.
    public var canGoToLast: Bool {
        guard isNavigable, let lastPageIndex else { return false }
        return pagination.pageIndex < lastPageIndex
    }

    /// Why Last is disabled, for its tooltip, when it isn't obvious.
    public var lastPageUnavailableReason: String? {
        count == .unavailable ? "Last Page isn’t available: counting timed out" : nil
    }

    /// "51–100 of 1,234", "51–100 of many", "51–100" while counting, "No documents", or nothing
    /// after a failed query.
    public func readout(locale: Locale) -> String {
        guard !hasFailed else { return "" }
        guard documentsOnPage > 0 else { return "No documents" }
        let first = pagination.offset + 1
        let last = pagination.offset + documentsOnPage
        let range = Self.number(first, locale) + "–" + Self.number(last, locale)
        switch count {
        case .counting: return range
        case .unavailable: return range + " of many"
        // A count taken before a burst of inserts can trail the page; never show "of" less.
        case .known(let total): return range + " of " + Self.number(max(total, last), locale)
        }
    }

    private static func number(_ value: Int, _ locale: Locale) -> String {
        value.formatted(.number.locale(locale))
    }
}

/// The pager's trailing status: "1 document selected · 4 ms".
public enum PagerStatus {
    public static let running = "Running query… ⌘. to cancel"

    public static func text(selectedCount: Int, duration: Duration?, locale: Locale) -> String {
        var parts: [String] = []
        if selectedCount > 0 {
            let noun = selectedCount == 1 ? "document" : "documents"
            parts.append(selectedCount.formatted(.number.locale(locale)) + " \(noun) selected")
        }
        if let duration {
            parts.append(durationText(duration, locale: locale))
        }
        return parts.joined(separator: " · ")
    }

    /// Whole milliseconds, as the design system writes them: "4 ms", "1,204 ms", "< 1 ms".
    public static func durationText(_ duration: Duration, locale: Locale) -> String {
        let milliseconds = duration / .milliseconds(1)
        guard milliseconds >= 0.5 else { return "< 1 ms" }
        return Int(milliseconds.rounded()).formatted(.number.locale(locale)) + " ms"
    }
}
