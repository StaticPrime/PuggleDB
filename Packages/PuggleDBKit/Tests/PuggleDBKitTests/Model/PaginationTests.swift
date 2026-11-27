import Testing
@testable import PuggleDBKit

/// Pages cut up the user's own skip and limit: with Skip 10 and Limit 120, pages of 50 show
/// results 11–60, 61–110 and 111–130, and nothing past that is ever fetched.
@Suite("Pagination")
struct PaginationTests {
    struct WindowCase: Sendable, CustomTestStringConvertible {
        var pageIndex: Int
        var skip: Int
        var limit: Int?
        var expected: PageWindow
        var testDescription: String { "page \(pageIndex), skip \(skip), limit \(limit.map(String.init) ?? "none")" }
    }

    struct CountCase: Sendable, CustomTestStringConvertible {
        var total: Int
        var pageSize: Int
        var expected: Int
        var testDescription: String { "\(total) results in pages of \(pageSize)" }
    }

    struct ResizeCase: Sendable, CustomTestStringConvertible {
        var from: Pagination
        var newSize: Int
        var expectedIndex: Int
        var testDescription: String { "page \(from.pageIndex) of \(from.pageSize) → \(newSize)" }
    }

    static let windowCases: [WindowCase] = [
        WindowCase(pageIndex: 0, skip: 0, limit: nil, expected: PageWindow(skip: 0, limit: 50)),
        WindowCase(pageIndex: 1, skip: 0, limit: nil, expected: PageWindow(skip: 50, limit: 50)),
        WindowCase(pageIndex: 1, skip: 10, limit: nil, expected: PageWindow(skip: 60, limit: 50)),
        WindowCase(pageIndex: 0, skip: 10, limit: 120, expected: PageWindow(skip: 10, limit: 50)),
        WindowCase(pageIndex: 1, skip: 10, limit: 120, expected: PageWindow(skip: 60, limit: 50)),
        WindowCase(pageIndex: 2, skip: 10, limit: 120, expected: PageWindow(skip: 110, limit: 20)),
        WindowCase(pageIndex: 3, skip: 10, limit: 120, expected: PageWindow(skip: 160, limit: 0)),
        WindowCase(pageIndex: 0, skip: 0, limit: 5, expected: PageWindow(skip: 0, limit: 5)),
        WindowCase(pageIndex: 1, skip: 0, limit: 100, expected: PageWindow(skip: 50, limit: 50)),
        WindowCase(pageIndex: 2, skip: 0, limit: 100, expected: PageWindow(skip: 100, limit: 0)),
        WindowCase(pageIndex: 0, skip: -5, limit: nil, expected: PageWindow(skip: 0, limit: 50)),
    ]

    @Test("Each page asks for the user's skip plus earlier pages, and never passes the user's limit: catches results 121+ fetched",
          arguments: windowCases)
    func window(_ testCase: WindowCase) {
        let pagination = Pagination(pageSize: 50, pageIndex: testCase.pageIndex)
        #expect(pagination.window(skip: testCase.skip, limit: testCase.limit) == testCase.expected)
        #expect(pagination.window(for: QuerySpec(skip: testCase.skip, limit: testCase.limit)) == testCase.expected)
    }

    @Test("A page past the user's limit is empty, so nothing is fetched (a find limit of 0 means no limit): catches fetching all")
    func pastTheLimitIsEmpty() {
        #expect(Pagination(pageSize: 50, pageIndex: 3).window(skip: 10, limit: 120).isEmpty)
        #expect(!Pagination(pageSize: 50, pageIndex: 2).window(skip: 10, limit: 120).isEmpty)
    }

    @Test("A page index so large its offset overflows never asks for a negative skip: catches a server error from a wrapped offset")
    func offsetOverflowNeverGoesNegative() {
        let window = Pagination(pageSize: 200, pageIndex: Int.max / 100).window(skip: 0, limit: nil)
        #expect(window.skip >= 0)
    }

    @Test("A skip that overflows with the page offset saturates instead of trapping: catches a crash on a huge skip")
    func skipOverflowSaturates() {
        #expect(Pagination(pageSize: 50, pageIndex: 1).window(skip: Int.max, limit: nil).skip == Int.max)
    }

    @Test("Page size and index are clamped to valid values: catches a division by zero or a negative offset")
    func initClamps() {
        let pagination = Pagination(pageSize: 0, pageIndex: -3)
        #expect(pagination.pageSize == 1)
        #expect(pagination.pageIndex == 0)
        #expect(Pagination().pageSize == 50)
        #expect(Pagination.pageSizes == [1, 5, 10, 25, 50, 100, 200, 500, 1000])
        #expect(Pagination.pageSizes.contains(Pagination.defaultPageSize))
    }

    static let countCases: [CountCase] = [
        CountCase(total: 0, pageSize: 50, expected: 1),
        CountCase(total: 1, pageSize: 50, expected: 1),
        CountCase(total: 50, pageSize: 50, expected: 1),
        CountCase(total: 51, pageSize: 50, expected: 2),
        CountCase(total: 100, pageSize: 50, expected: 2),
        CountCase(total: 1234, pageSize: 50, expected: 25),
        CountCase(total: 1234, pageSize: 200, expected: 7),
        CountCase(total: 200, pageSize: 200, expected: 1),
        CountCase(total: -1, pageSize: 50, expected: 1),
    ]

    @Test("Page count rounds up, is exact on multiples, and an empty result still has one page: catches an off-by-one Last page",
          arguments: countCases)
    func pageCount(_ testCase: CountCase) {
        #expect(Pagination.pageCount(total: testCase.total, pageSize: testCase.pageSize) == testCase.expected)
    }

    static let resizeCases: [ResizeCase] = [
        ResizeCase(from: Pagination(pageSize: 50, pageIndex: 3), newSize: 200, expectedIndex: 0),
        ResizeCase(from: Pagination(pageSize: 50, pageIndex: 5), newSize: 100, expectedIndex: 2),
        ResizeCase(from: Pagination(pageSize: 200, pageIndex: 1), newSize: 50, expectedIndex: 4),
        ResizeCase(from: Pagination(pageSize: 100, pageIndex: 3), newSize: 200, expectedIndex: 1),
        ResizeCase(from: Pagination(pageSize: 50, pageIndex: 0), newSize: 100, expectedIndex: 0),
    ]

    @Test("Changing page size lands on the page holding the first visible document: catches jumping back to page 1",
          arguments: resizeCases)
    func resize(_ testCase: ResizeCase) {
        let resized = testCase.from.resized(to: testCase.newSize)
        #expect(resized.pageSize == testCase.newSize)
        #expect(resized.pageIndex == testCase.expectedIndex)
        let firstVisible = testCase.from.offset
        #expect(resized.offset <= firstVisible && firstVisible < resized.offset + testCase.newSize)
    }
}
