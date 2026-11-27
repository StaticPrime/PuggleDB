import Foundation
import Testing
@testable import PuggleDBKit

/// The pager's readout and button states. The UI only draws these.
@Suite("Pager state")
struct PagerStateTests {
    private static let english = Locale(identifier: "en_US")

    private static func pager(
        page: Int,
        size: Int = 50,
        documents: Int,
        count: ResultCount,
        limit: Int? = nil
    ) -> PagerState {
        PagerState(pagination: Pagination(pageSize: size, pageIndex: page), limit: limit, documentsOnPage: documents, count: count)
    }

    // MARK: Readout

    @Test("The readout reads \"51–100 of 1,234\": catches a hyphen, an ungrouped total or an off-by-one range")
    func readoutWithCount() {
        #expect(Self.pager(page: 1, documents: 50, count: .known(1234)).readout(locale: Self.english) == "51\u{2013}100 of 1,234")
        #expect(Self.pager(page: 24, documents: 34, count: .known(1234)).readout(locale: Self.english) == "1,201\u{2013}1,234 of 1,234")
        #expect(Self.pager(page: 0, documents: 1, count: .known(1)).readout(locale: Self.english) == "1\u{2013}1 of 1")
    }

    @Test("A count that timed out reads \"of many\", and one still counting shows only the range: catches \"of 0\" while counting")
    func readoutWithoutCount() {
        #expect(Self.pager(page: 1, documents: 50, count: .unavailable).readout(locale: Self.english) == "51\u{2013}100 of many")
        #expect(Self.pager(page: 1, documents: 50, count: .counting).readout(locale: Self.english) == "51\u{2013}100")
    }

    @Test("An empty page reads \"No documents\", and a failed query shows no readout: catches a stale range after a failure")
    func readoutEmptyAndFailed() {
        #expect(Self.pager(page: 0, documents: 0, count: .known(0)).readout(locale: Self.english) == "No documents")
        #expect(Self.pager(page: 0, documents: 0, count: .counting).readout(locale: Self.english) == "No documents")
        var failed = Self.pager(page: 1, documents: 50, count: .known(1234))
        failed.hasFailed = true
        #expect(failed.readout(locale: Self.english).isEmpty)
    }

    @Test("The total is never less than the last result shown: catches \"51–100 of 60\" from a count taken before inserts")
    func readoutTotalNeverTrailsThePage() {
        #expect(Self.pager(page: 1, documents: 50, count: .known(60)).readout(locale: Self.english) == "51\u{2013}100 of 100")
    }

    @Test("Numbers are grouped for the given locale, not the Mac's: catches a readout formatted with the test machine's locale")
    func readoutUsesLocale() {
        let pager = Self.pager(page: 1, documents: 50, count: .known(1234))
        #expect(pager.readout(locale: Locale(identifier: "de_DE")) == "51\u{2013}100 of 1.234")
    }

    // MARK: Navigation

    @Test("First and Previous are disabled on the first page and enabled after it: catches paging to page -1")
    func firstAndPrevious() {
        let first = Self.pager(page: 0, documents: 50, count: .known(1234))
        #expect(!first.canGoToFirst)
        #expect(!first.canGoToPrevious)
        let second = Self.pager(page: 1, documents: 50, count: .known(1234))
        #expect(second.canGoToFirst)
        #expect(second.canGoToPrevious)
    }

    @Test("With a count, Next and Last are enabled until the last page: catches an extra empty page after results 1,201–1,234")
    func nextAndLastWithCount() {
        let beforeLast = Self.pager(page: 23, documents: 50, count: .known(1234))
        #expect(beforeLast.canGoToNext)
        #expect(beforeLast.canGoToLast)
        #expect(beforeLast.lastPageIndex == 24)
        let last = Self.pager(page: 24, documents: 34, count: .known(1234))
        #expect(!last.canGoToNext)
        #expect(!last.canGoToLast)
        let exact = Self.pager(page: 1, documents: 50, count: .known(100))
        #expect(!exact.canGoToNext)
        let empty = Self.pager(page: 0, documents: 0, count: .known(0))
        #expect(!empty.canGoToNext)
        #expect(!empty.canGoToLast)
    }

    @Test("Without a count, Next depends on a full page and room under the user's limit: catches Next into a page past the limit")
    func nextWithoutCount() {
        #expect(Self.pager(page: 0, documents: 50, count: .counting).canGoToNext)
        #expect(Self.pager(page: 0, documents: 50, count: .unavailable).canGoToNext)
        #expect(!Self.pager(page: 0, documents: 30, count: .unavailable).canGoToNext)
        #expect(!Self.pager(page: 1, documents: 50, count: .unavailable, limit: 100).canGoToNext)
        #expect(Self.pager(page: 1, documents: 50, count: .unavailable, limit: 120).canGoToNext)
    }

    @Test("Last needs a count: disabled for \"of many\", with a tooltip, and while counting: catches Last to a guessed page")
    func lastWithoutCount() {
        let unavailable = Self.pager(page: 0, documents: 50, count: .unavailable)
        #expect(!unavailable.canGoToLast)
        #expect(unavailable.lastPageIndex == nil)
        #expect(unavailable.lastPageUnavailableReason == "Last Page isn\u{2019}t available: counting timed out")
        let counting = Self.pager(page: 0, documents: 50, count: .counting)
        #expect(!counting.canGoToLast)
        #expect(counting.lastPageUnavailableReason == nil)
        #expect(Self.pager(page: 0, documents: 50, count: .known(1234)).lastPageUnavailableReason == nil)
    }

    @Test("Every paging button is disabled while a query runs or after it failed: catches paging during a running query",
          arguments: [true, false])
    func disabledWhileRunningOrFailed(_ isRunning: Bool) {
        var pager = Self.pager(page: 5, documents: 50, count: .known(1234))
        pager.isRunning = isRunning
        pager.hasFailed = !isRunning
        #expect(!pager.canGoToFirst)
        #expect(!pager.canGoToPrevious)
        #expect(!pager.canGoToNext)
        #expect(!pager.canGoToLast)
    }

    // MARK: Status

    @Test("The status reads \"1 document selected · 4 ms\", pluralized and grouped: catches \"1 documents\"")
    func statusText() {
        #expect(PagerStatus.text(selectedCount: 1, duration: .milliseconds(4), locale: Self.english) == "1 document selected · 4 ms")
        #expect(PagerStatus.text(selectedCount: 2, duration: nil, locale: Self.english) == "2 documents selected")
        #expect(PagerStatus.text(selectedCount: 1204, duration: nil, locale: Self.english) == "1,204 documents selected")
        #expect(PagerStatus.text(selectedCount: 0, duration: .milliseconds(4), locale: Self.english) == "4 ms")
        #expect(PagerStatus.text(selectedCount: 0, duration: nil, locale: Self.english).isEmpty)
    }

    @Test("Durations are whole milliseconds, grouped, with \"< 1 ms\" for tiny ones: catches \"0 ms\" or \"1204.4 ms\"")
    func durationText() {
        #expect(PagerStatus.durationText(.microseconds(300), locale: Self.english) == "< 1 ms")
        #expect(PagerStatus.durationText(.microseconds(500), locale: Self.english) == "1 ms")
        #expect(PagerStatus.durationText(.microseconds(4_400), locale: Self.english) == "4 ms")
        #expect(PagerStatus.durationText(.microseconds(4_600), locale: Self.english) == "5 ms")
        #expect(PagerStatus.durationText(.milliseconds(1204), locale: Self.english) == "1,204 ms")
    }

    @Test("The running status names the cancel shortcut: catches a status that hides how to stop a query")
    func runningText() {
        #expect(PagerStatus.running == "Running query\u{2026} \u{2318}. to cancel")
    }
}
