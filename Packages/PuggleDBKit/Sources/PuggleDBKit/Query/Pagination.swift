/// Which page of a query's results is showing. Pages cut up the user's own skip and limit:
/// with Skip 10 and Limit 120, pages of 50 show results 11–60, 61–110 and 111–130.
public struct Pagination: Hashable, Sendable, Codable {
    /// The page sizes offered, everywhere a size is chosen.
    public static let pageSizes = [1, 5, 10, 25, 50, 100, 200, 500, 1000]
    public static let defaultPageSize = 50

    public var pageSize: Int
    /// 0-based.
    public var pageIndex: Int

    public init(pageSize: Int = Pagination.defaultPageSize, pageIndex: Int = 0) {
        self.pageSize = max(pageSize, 1)
        self.pageIndex = max(pageIndex, 0)
    }

    /// Results before this page, counted from the user's skip. Saturates instead of wrapping, so
    /// a corrupt page index can't produce a negative skip.
    public var offset: Int {
        let (offset, overflow) = pageIndex.multipliedReportingOverflow(by: pageSize)
        return overflow ? Int.max : offset
    }

    /// What to ask the server for: the user's skip plus the pages before this one, and at most a
    /// page, clamped so the pages never go past the user's limit. A limit of 0 or less means no
    /// limit, as it does to MongoDB itself.
    public func window(skip: Int, limit: Int?) -> PageWindow {
        let (serverSkip, overflow) = max(skip, 0).addingReportingOverflow(offset)
        let pageLimit = limit.flatMap { $0 > 0 ? $0 : nil }.map { min(pageSize, max($0 - offset, 0)) } ?? pageSize
        return PageWindow(skip: overflow ? Int.max : serverSkip, limit: pageLimit)
    }

    public func window(for spec: QuerySpec) -> PageWindow {
        window(skip: spec.skip, limit: spec.limit)
    }

    /// Pages in `total` results; an empty result still has one (empty) page.
    public static func pageCount(total: Int, pageSize: Int) -> Int {
        max(1, (max(total, 0) + pageSize - 1) / max(pageSize, 1))
    }

    /// A new page size, on the page that holds this page's first result, so it stays on screen.
    public func resized(to newSize: Int) -> Pagination {
        Pagination(pageSize: newSize, pageIndex: offset / max(newSize, 1))
    }

    private enum CodingKeys: String, CodingKey {
        case pageSize, pageIndex
    }

    /// Decodes through the clamping init, so a damaged value can't give a page size of 0.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            pageSize: try container.decodeIfPresent(Int.self, forKey: .pageSize) ?? Self.defaultPageSize,
            pageIndex: try container.decodeIfPresent(Int.self, forKey: .pageIndex) ?? 0
        )
    }
}

/// One page's `skip` and `limit` on the server. A limit of 0 means the page lies past the user's
/// limit, so there's nothing to fetch (a `find` limit of 0 would mean no limit).
public struct PageWindow: Hashable, Sendable {
    public var skip: Int
    public var limit: Int

    public init(skip: Int, limit: Int) {
        self.skip = skip
        self.limit = limit
    }

    public var isEmpty: Bool { limit == 0 }
}
