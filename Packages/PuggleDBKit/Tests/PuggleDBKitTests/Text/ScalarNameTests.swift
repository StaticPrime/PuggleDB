import Testing
@testable import PuggleDBKit

/// Names written as literals in tests, as the grid's columns name a row's values: `["id": "1"]`. Only the tests have
/// it: in the Kit, `.map(ScalarName.init)` would be ambiguous with it.
extension ScalarName: ExpressibleByStringLiteral {
    public init(stringLiteral value: String) {
        self.init(value)
    }
}

/// Names told apart by their scalars, as pickers of names choose them.
@Suite("Names told apart scalar by scalar", .timeLimit(.minutes(1)))
struct ScalarNameTests {
    @Test("A name set through its scalar name, to one that differs only in how an accent is written, is set as written: catches the old one kept, as String's == takes them for one")
    func setThroughScalarName() {
        var database = EquivalentNames.composed
        #expect(database.scalarName == ScalarName(EquivalentNames.composed) && database.scalarName != ScalarName(EquivalentNames.decomposed))
        database.scalarName = ScalarName(EquivalentNames.decomposed)
        #expect(EquivalentNames.same(database, EquivalentNames.decomposed))
    }
}
