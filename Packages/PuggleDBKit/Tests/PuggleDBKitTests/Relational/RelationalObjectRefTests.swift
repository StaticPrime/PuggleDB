import Foundation
import Testing
@testable import PuggleDBKit

/// Refs to tables and other objects: one object only when database, schema and name are the same scalar by scalar, as
/// PostgreSQL and MySQL compare names, and saved as they always were.
@Suite("Relational object refs", .timeLimit(.minutes(1)))
struct RelationalObjectRefTests {
    private static let composed = "caf\u{E9}"
    private static let decomposed = "cafe\u{301}"

    @Test("Names that differ only in how an accent is written are two objects, in sets and dictionaries too: catches two tables sharing one tab, one entry or one list of columns")
    func equivalentNames() {
        let refs = [RelationalObjectRef(database: "shop", schema: "", name: Self.composed), RelationalObjectRef(database: "shop", schema: "", name: Self.decomposed),
                    RelationalObjectRef(database: Self.composed, schema: "", name: "t"), RelationalObjectRef(database: Self.decomposed, schema: "", name: "t"),
                    RelationalObjectRef(database: "shop", schema: Self.composed, name: "t"), RelationalObjectRef(database: "shop", schema: Self.decomposed, name: "t")]
        #expect(refs[0] != refs[1] && refs[2] != refs[3] && refs[4] != refs[5])
        #expect(Set(refs).count == refs.count)
        var byRef: [RelationalObjectRef: Int] = [:]
        for (index, ref) in refs.enumerated() { byRef[ref] = index }
        #expect(byRef.count == refs.count && refs.indices.allSatisfy { byRef[refs[$0]] == $0 }, "\(byRef)")
        let again = RelationalObjectRef(database: "shop", schema: "", name: "caf" + "\u{E9}")
        #expect(again == refs[0] && Set([refs[0], again]).count == 1 && byRef[again] == 0)
    }

    @Test("A ref saves as it always has and reads back as written: catches tasks saved before no longer reading, or a name read back composed")
    func encoding() throws {
        let ref = RelationalObjectRef(database: "shop", schema: "dbo", name: Self.decomposed)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let text = String(decoding: try encoder.encode(ref), as: UTF8.self)
        #expect(text == "{\"database\":\"shop\",\"name\":\"\(Self.decomposed)\",\"schema\":\"dbo\"}")
        let read = try JSONDecoder().decode(RelationalObjectRef.self, from: Data(text.utf8))
        #expect(read == ref && Array(read.name.unicodeScalars) == Array(Self.decomposed.unicodeScalars))
        #expect(read != RelationalObjectRef(database: "shop", schema: "dbo", name: Self.composed))
    }

    @Test("An import of several files takes tables whose names differ only in how an accent is written for two: catches one file waiting for, or emptying, the other’s table")
    func importTargets() {
        let one = RelationalObjectRef(database: "shop", schema: "", name: Self.composed)
        let other = RelationalObjectRef(database: "shop", schema: "", name: Self.decomposed)
        #expect(!ScalarName.same(one.importTargetName, other.importTargetName), "\(one.importTargetName.debugDescription) \(other.importTargetName.debugDescription)")
        let together = RelationalImportJob.emptiedTogether([one, other], precedents: [one: [other]])
        #expect(together[one] == [one, other] && together[other] == [one, other], "\(together)")
    }

    @Test("Routines, schemas, indexes, triggers and other objects whose names differ only in how an accent is written are two targets, in sets too, and save as they always have: catches one routine’s or trigger’s definition tab, script or selection taken for the other’s")
    func equivalentTargets() throws {
        let table = RelationalObjectRef(database: "shop", schema: "", name: "orders")
        func routine(_ name: String) -> RelationalRoutine { RelationalRoutine(database: "shop", schema: "", name: name, routineID: "PROCEDURE", kind: .procedure) }
        #expect(routine(Self.composed) != routine(Self.decomposed) && routine(Self.composed) == routine("caf" + "\u{E9}"))
        #expect(Set([routine(Self.composed), routine(Self.decomposed), routine(Self.composed)]).count == 2)
        let targets: [RelationalDefinitionTarget] = [Self.composed, Self.decomposed].flatMap { name -> [RelationalDefinitionTarget] in
            [.object(RelationalObjectRef(database: "shop", schema: "", name: name), .table), .routine(routine(name)), .schema(database: "shop", name: name),
             .index(table, name), .trigger(table, name), .other(kind: "event", database: "shop", schema: nil, name: name, parent: nil),
             .other(kind: "check", database: nil, schema: nil, name: name, parent: table), .schema(database: name, name: "dbo")]
        }
        #expect(Set(targets).count == targets.count && Set(targets + targets).count == targets.count)
        #expect(targets.indices.allSatisfy { index in targets.indices.allSatisfy { (targets[index] == targets[$0]) == (index == $0) } })
        #expect(RelationalDefinitionTarget.index(table, "a") != .trigger(table, "a") && RelationalDefinitionTarget.index(table, "a") == .index(table, "a"))
        let read = try JSONDecoder().decode([RelationalDefinitionTarget].self, from: try JSONEncoder().encode(targets))
        #expect(read == targets && read.map(\.name).map { Array($0.unicodeScalars) } == targets.map(\.name).map { Array($0.unicodeScalars) })
    }
}
