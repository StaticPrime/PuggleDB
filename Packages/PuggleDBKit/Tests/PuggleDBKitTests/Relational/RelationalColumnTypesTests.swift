import Foundation
import Testing
@testable import PuggleDBKit

/// A table’s columns’ types by name: one column only when the names are the same scalar by scalar, as PostgreSQL and
/// MySQL tell column names apart that differ only in how an accent is written.
@Suite("Relational column types", .timeLimit(.minutes(1)))
struct RelationalColumnTypesTests {
    private static let composed = "caf\u{E9}"
    private static let decomposed = "cafe\u{301}"
    private static let binary = RelationalColumnType(name: "varbinary(16)", category: .binary)
    private static let text = RelationalColumnType(name: "varchar(40)", category: .text)

    @Test("Two columns whose names differ only in how an accent is written keep a type each, however the types are made: catches the second column’s type taking the first’s place")
    func accentTwins() {
        let literal: RelationalColumnTypes = [Self.composed: Self.binary, Self.decomposed: Self.text]
        let listed = RelationalColumnTypes([(Self.composed, Self.binary), (Self.decomposed, Self.text)])
        for types in [literal, listed] {
            #expect(types[Self.composed] == Self.binary && types[Self.decomposed] == Self.text)
            #expect(types.columns.count == 2 && !types.isEmpty)
            #expect(types["caf" + "\u{E9}"] == Self.binary && types["other"] == nil)
        }
        #expect(literal == listed)
        // Set and removed one at a time.
        var changed = literal
        changed[Self.decomposed] = Self.binary
        #expect(changed[Self.composed] == Self.binary && changed[Self.decomposed] == Self.binary)
        changed[Self.composed] = nil
        #expect(changed.columns.count == 1 && changed[Self.composed] == nil && changed[Self.decomposed] == Self.binary)
        // Keyed by String, as a writer that takes them so looks them up, the two are one.
        #expect(literal.keyedByText.count == 1)
        #expect(RelationalColumnTypes().isEmpty)
    }

    @Test("Of two columns with one name, scalar by scalar, the first’s type is kept, and types keyed by String read as they are: catches a later column’s type taking the place of the one listed first")
    func firstOfOneName() {
        let types = RelationalColumnTypes([("id", Self.binary), ("name", Self.text), ("id", Self.text)])
        #expect(types["id"] == Self.binary && types["name"] == Self.text && types.columns.count == 2)
        let keyed = RelationalColumnTypes(["id": Self.binary, "name": Self.text])
        #expect(keyed == RelationalColumnTypes([("id", Self.binary), ("name", Self.text)]))
    }
}
