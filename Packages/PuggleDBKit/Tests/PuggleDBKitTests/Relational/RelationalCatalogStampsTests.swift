import Foundation
import Testing
@testable import PuggleDBKit

/// The catalog stamps the explorer of every SQL kind keeps, to tell which databases changed since it last looked.
@Suite("Explorer catalog stamps", .timeLimit(.minutes(1)))
struct RelationalCatalogStampsTests {
    private static let composed = "caf\u{E9}", decomposed = "cafe\u{301}"

    @Test("A database read for the first time hasn’t changed, one whose stamp differs has, and one left out of a reading keeps its stamp: catches a refresh of every database at the first check, or a change missed after a database couldn’t be read")
    func changes() {
        var stamps = RelationalCatalogStamps()
        #expect(stamps.take([ScalarName("shop"): "1", ScalarName("crm"): "5"]).isEmpty)
        #expect(stamps.take([ScalarName("shop"): "1"]).isEmpty && stamps.stamps[ScalarName("crm")] == "5")
        #expect(stamps.take([ScalarName("shop"): "2", ScalarName("crm"): "6", ScalarName("new"): "1"]) == ["crm", "shop"])
        #expect(stamps.stamps == [ScalarName("shop"): "2", ScalarName("crm"): "6", ScalarName("new"): "1"])
    }

    @Test("Two databases whose names differ only in how an accent is written keep a stamp each, and a change to one is reported for it alone: catches the two sharing one stamp, so a change to either is missed or reported for the other")
    func namesWrittenTwoWays() {
        var stamps = RelationalCatalogStamps()
        #expect(stamps.take([ScalarName(Self.composed): "1", ScalarName(Self.decomposed): "7"]).isEmpty && stamps.stamps.count == 2)
        let changed = stamps.take([ScalarName(Self.composed): "1", ScalarName(Self.decomposed): "8"])
        #expect(changed.count == 1 && changed.first.map { ScalarName.same($0, Self.decomposed) } == true, "\(changed)")
        let other = stamps.take([ScalarName(Self.composed): "2", ScalarName(Self.decomposed): "8"])
        #expect(other.count == 1 && other.first.map { ScalarName.same($0, Self.composed) } == true, "\(other)")
        #expect(stamps.stamps[ScalarName(Self.composed)] == "2" && stamps.stamps[ScalarName(Self.decomposed)] == "8")
    }
}
