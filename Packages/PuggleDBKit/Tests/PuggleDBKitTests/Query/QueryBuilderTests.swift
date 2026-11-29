import Foundation
import Testing
@testable import PuggleDBKit

/// The visual query builder: what it writes into the query bar, what it reads back, and how dragging moves things.
@Suite("Query builder")
struct QueryBuilderTests {
    private func text(_ document: BSONDocument) -> String { ShellSyntax.format(.document(document)) }

    private func builder(_ filterText: String, projection: String? = nil, sort: String? = nil) throws -> QueryBuilder {
        QueryBuilder(filter: try ShellSyntax.parseDocument(filterText),
                     projection: try projection.map { try ShellSyntax.parseDocument($0) },
                     sort: try sort.map { try ShellSyntax.parseDocument($0) })
    }

    @Test("An empty builder is an empty query with no projection or sort")
    func empty() {
        let builder = QueryBuilder()
        #expect(builder.filter.isEmpty)
        #expect(builder.projectionDocument == nil)
        #expect(builder.sortDocument == nil)
        #expect(builder.isEmpty)
    }

    @Test("Conditions on different fields in an all group read as one document, the way people write queries")
    func allGroupMergesFields() {
        var builder = QueryBuilder()
        builder.add(Condition(field: "status", op: .equals, value: .string("A")))
        builder.add(Condition(field: "qty", op: .lessThan, value: .int32(30)))
        #expect(text(builder.filter) == #"{ status: "A", qty: { $lt: 30 } }"#)
    }

    @Test("Two conditions on one field combine their operators: catches a range written as two documents")
    func rangeOnOneField() {
        var builder = QueryBuilder()
        builder.add(Condition(field: "qty", op: .greaterThan, value: .int32(5)))
        builder.add(Condition(field: "qty", op: .lessThanOrEqual, value: .int32(10)))
        #expect(text(builder.filter) == "{ qty: { $gt: 5, $lte: 10 } }")
    }

    @Test("Conditions that clash on one field fall back to $and: catches the second silently replacing the first")
    func clashUsesAnd() {
        var builder = QueryBuilder()
        builder.add(Condition(field: "name", op: .equals, value: .string("Pug")))
        builder.add(Condition(field: "name", op: .contains, value: .string("ug")))
        #expect(text(builder.filter) == #"{ $and: [{ name: "Pug" }, { name: { $regex: "ug" } }] }"#)
    }

    @Test("Any and none groups become $or and $nor")
    func orAndNor() {
        var builder = QueryBuilder(root: ConditionGroup(match: .any))
        builder.add(Condition(field: "status", op: .equals, value: .string("A")))
        builder.add(Condition(field: "qty", op: .lessThan, value: .int32(30)))
        #expect(text(builder.filter) == #"{ $or: [{ status: "A" }, { qty: { $lt: 30 } }] }"#)
        builder.setMatch(.none, of: builder.root.id)
        #expect(text(builder.filter) == #"{ $nor: [{ status: "A" }, { qty: { $lt: 30 } }] }"#)
    }

    @Test("Each group labels its conditions: Where and And, Either and Or, Neither and Nor")
    func labels() {
        #expect(ConditionGroup.Match.all.label(at: 0) == "Where")
        #expect(ConditionGroup.Match.all.label(at: 1) == "And")
        #expect(ConditionGroup.Match.any.label(at: 0) == "Either")
        #expect(ConditionGroup.Match.any.label(at: 2) == "Or")
        #expect(ConditionGroup.Match.none.label(at: 1) == "Nor")
    }

    @Test("A nested group sits in the query beside the other conditions")
    func nestedGroup() {
        var builder = QueryBuilder()
        builder.add(Condition(field: "species", op: .equals, value: .string("dog")))
        let group = builder.addGroup(.any)
        builder.add(Condition(field: "breed", op: .equals, value: .string("pug")), to: group)
        builder.add(Condition(field: "age", op: .lessThan, value: .int32(2)), to: group)
        #expect(text(builder.filter) == #"{ species: "dog", $or: [{ breed: "pug" }, { age: { $lt: 2 } }] }"#)
    }

    @Test("Empty groups and conditions without a field are left out of the query")
    func incompleteLeftOut() {
        var builder = QueryBuilder()
        builder.addGroup(.any)
        builder.add(Condition(field: "", op: .equals, value: .int32(1)))
        builder.add(Condition(field: "tags", op: .isOneOf, value: .null))
        builder.add(Condition(field: "n", op: .between, value: .array([.int32(1)])))
        #expect(builder.filter.isEmpty)
    }

    @Test("Every operator writes the query operator it stands for", arguments: [
        (ConditionOperator.notEquals, BSONValue.int32(1), "{ a: { $ne: 1 } }"),
        (.greaterThanOrEqual, .int32(1), "{ a: { $gte: 1 } }"),
        (.lessThanOrEqual, .int32(1), "{ a: { $lte: 1 } }"),
        (.isOneOf, .array([.int32(1), .int32(2)]), "{ a: { $in: [1, 2] } }"),
        (.isNotOneOf, .array([.int32(1)]), "{ a: { $nin: [1] } }"),
        (.containsAll, .array([.string("x")]), #"{ a: { $all: ["x"] } }"#),
        (.exists, .bool(true), "{ a: { $exists: true } }"),
        (.doesNotExist, .bool(false), "{ a: { $exists: false } }"),
        (.isNull, .null, "{ a: null }"),
        (.isNotNull, .null, "{ a: { $ne: null } }"),
        (.beginsWith, .string("Pu"), #"{ a: { $regex: "^Pu" } }"#),
        (.endsWith, .string("g."), #"{ a: { $regex: "g\\.$" } }"#),
        (.doesNotBeginWith, .string("x"), "{ a: { $not: /^x/ } }"),
        (.doesNotEndWith, .string("x"), "{ a: { $not: /x$/ } }"),
        (.hasType, .string("string"), #"{ a: { $type: "string" } }"#),
        (.doesNotHaveType, .string("null"), #"{ a: { $not: { $type: "null" } } }"#),
        (.arraySize, .int32(3), "{ a: { $size: 3 } }"),
        (.between, .array([.int32(1), .int32(9)]), "{ a: { $gte: 1, $lte: 9 } }"),
        (.betweenExclusive, .array([.int32(1), .int32(9)]), "{ a: { $gt: 1, $lt: 9 } }"),
        (.betweenFromInclusive, .array([.int32(1), .int32(9)]), "{ a: { $gte: 1, $lt: 9 } }"),
        (.betweenToInclusive, .array([.int32(1), .int32(9)]), "{ a: { $gt: 1, $lte: 9 } }"),
    ])
    func operators(op: ConditionOperator, value: BSONValue, expected: String) {
        var builder = QueryBuilder()
        builder.add(Condition(field: "a", op: op, value: value))
        #expect(text(builder.filter) == expected)
    }

    @Test("Text operators escape the text and can ignore case: catches a dot matching any character")
    func textOperators() {
        let contains = Condition(field: "email", op: .contains, value: .string("pug.io"), ignoresCase: true)
        #expect(text(contains.filterDocument) == #"{ email: { $regex: "pug\\.io", $options: "i" } }"#)
        let excludes = Condition(field: "name", op: .doesNotContain, value: .string("cat"))
        #expect(text(excludes.filterDocument) == "{ name: { $not: /cat/ } }")
    }

    @Test("Text index search needs no field and searches the collection's text index")
    func textSearch() {
        var builder = QueryBuilder()
        builder.add(Condition(field: "", op: .textSearch, value: .string("pug life")))
        builder.add(Condition(field: "age", op: .lessThan, value: .int32(3)))
        #expect(text(builder.filter) == #"{ $text: { $search: "pug life" }, age: { $lt: 3 } }"#)
    }

    @Test("Equality with a document of operators uses $eq, so it isn't read as operators")
    func equalityWithOperatorDocument() {
        let condition = Condition(field: "meta", op: .equals, value: .document(["$size": .int32(1)]))
        #expect(text(condition.filterDocument) == "{ meta: { $eq: { $size: 1 } } }")
    }

    @Test("An array-element group writes $elemMatch, on the element itself or on its fields")
    func arrayElementGroups() {
        var builder = QueryBuilder()
        let scores = builder.addGroup(.arrayElement)
        builder.updateGroup(scores) { $0.arrayField = "scores" }
        builder.add(Condition(field: "", op: .greaterThanOrEqual, value: .int32(80)), to: scores)
        builder.add(Condition(field: "", op: .lessThan, value: .int32(85)), to: scores)
        #expect(text(builder.filter) == "{ scores: { $elemMatch: { $gte: 80, $lt: 85 } } }")

        var items = QueryBuilder()
        let group = items.addGroup(.arrayElement)
        items.updateGroup(group) { $0.arrayField = "items" }
        items.add(Condition(field: "sku", op: .equals, value: .string("pug-1")), to: group)
        items.add(Condition(field: "qty", op: .greaterThan, value: .int32(2)), to: group)
        #expect(text(items.filter) == #"{ items: { $elemMatch: { sku: "pug-1", qty: { $gt: 2 } } } }"#)
    }

    @Test("A single element equality inside $elemMatch is written with $eq")
    func elementEquality() {
        var builder = QueryBuilder()
        let group = builder.addGroup(.arrayElement)
        builder.updateGroup(group) { $0.arrayField = "interests" }
        builder.add(Condition(field: "", op: .equals, value: .string("Gaming")), to: group)
        #expect(text(builder.filter) == #"{ interests: { $elemMatch: { $eq: "Gaming" } } }"#)
    }

    @Test("Switched-off rows, groups and sections are left out without being deleted")
    func switches() {
        var builder = QueryBuilder()
        let kept = Condition(field: "a", op: .equals, value: .int32(1))
        let off = Condition(field: "b", op: .equals, value: .int32(2), isEnabled: false)
        builder.add(kept)
        builder.add(off)
        let group = builder.addGroup(.any)
        builder.add(Condition(field: "c", op: .exists), to: group)
        builder.updateGroup(group) { $0.isEnabled = false }
        builder.project("a", include: true)
        builder.sortBy("a", ascending: false)
        #expect(text(builder.filter) == "{ a: 1 }")
        builder.isQueryEnabled = false
        builder.isProjectionEnabled = false
        builder.isSortEnabled = false
        #expect(builder.filter.isEmpty)
        #expect(builder.projectionDocument == nil)
        #expect(builder.sortDocument == nil)
        #expect(builder.root.items.count == 3)
    }

    @Test("Projection and sort keep the builder's order")
    func projectionAndSort() {
        var builder = QueryBuilder()
        builder.project("name", include: true)
        builder.project("email", include: true)
        builder.project("_id", include: false)
        builder.sortBy("lastName", ascending: true)
        builder.sortBy("age", ascending: false)
        #expect(text(builder.projectionDocument ?? [:]) == "{ name: 1, email: 1, _id: 0 }")
        #expect(text(builder.sortDocument ?? [:]) == "{ lastName: 1, age: -1 }")
        #expect(!builder.projectionMixesModes)
        builder.project("password", include: false)
        #expect(builder.projectionMixesModes)
    }

    @Test("Adding a field already in the sort or projection changes it instead of repeating it")
    func noRepeats() {
        var builder = QueryBuilder()
        builder.sortBy("age", ascending: true)
        builder.sortBy("age", ascending: false)
        #expect(builder.sort.count == 1)
        #expect(builder.sort.first?.ascending == false)
    }

    @Test("Projection and sort rows change by ID, so a row added empty takes the field chosen for it: catches double-clicked rows stuck without a field")
    func projectionAndSortRowsByID() throws {
        var builder = QueryBuilder(projection: [ProjectionField(field: ""), ProjectionField(field: "")], sort: [SortField(field: "")])
        #expect(builder.projectionDocument == nil && builder.sortDocument == nil)
        let (first, second) = (builder.projection[0].id, builder.projection[1].id)
        builder.updateProjectionField(second) { $0.field = "email" }
        builder.updateProjectionField(first) { $0.field = "name" }
        builder.updateSortField(builder.sort[0].id) { $0.field = "age" }
        builder.updateSortField(builder.sort[0].id) { $0.ascending = false }
        #expect(text(builder.projectionDocument ?? [:]) == "{ name: 1, email: 1 }")
        #expect(text(builder.sortDocument ?? [:]) == "{ age: -1 }")
        // Two rows on one field: each changes on its own, and the first is the one written.
        builder.updateProjectionField(second) { $0.field = "name" }
        builder.updateProjectionField(second) { $0.include = false }
        #expect(builder.projection.map(\.include) == [true, false])
        #expect(text(builder.projectionDocument ?? [:]) == "{ name: 1 }")
        builder.updateSortField(builder.sort[0].id) { $0.isEnabled = false }
        #expect(builder.sortDocument == nil)
        builder.updateSortField(UUID()) { $0.field = "missing" }
        #expect(builder.sort.map(\.field) == ["age"])
        // A row written in the query bar the builder has no menu for keeps its value under its new name.
        var custom = try self.builder("{}", projection: "{ items: { $slice: 2 } }", sort: #"{ score: { $meta: "textScore" } }"#)
        custom.updateProjectionField(custom.projection[0].id) { $0.field = "lines" }
        custom.updateSortField(custom.sort[0].id) { $0.field = "relevance" }
        #expect(text(custom.projectionDocument ?? [:]) == "{ lines: { $slice: 2 } }")
        #expect(text(custom.sortDocument ?? [:]) == #"{ relevance: { $meta: "textScore" } }"#)
    }

    // MARK: Reading the query bar back

    @Test("What the builder writes reads back as the same query", arguments: [
        #"{ status: "A", qty: { $lt: 30 } }"#,
        "{ qty: { $gt: 5, $lte: 10 } }",
        #"{ $or: [{ status: "A" }, { qty: { $lt: 30 } }] }"#,
        #"{ species: "dog", $or: [{ breed: "pug" }, { age: { $lt: 2 } }] }"#,
        #"{ email: { $regex: "pug\\.io", $options: "i" } }"#,
        "{ name: { $not: /cat/ }, b: { $not: /^x/i } }",
        "{ tags: { $in: [1, 2] }, n: { $exists: false } }",
        #"{ a: { $type: "string" }, b: { $size: 3 }, c: { $not: { $type: "null" } } }"#,
        "{ a: null, b: { $ne: null } }",
        "{ scores: { $elemMatch: { $gte: 80, $lt: 85 } } }",
        #"{ items: { $elemMatch: { sku: "pug-1", qty: { $gt: 2 } } } }"#,
        #"{ $text: { $search: "pug" }, n: 1 }"#,
    ])
    func roundTrips(text filterText: String) throws {
        #expect(text(try builder(filterText).filter) == filterText)
    }

    @Test("Ranges read back as one range condition")
    func rangesReadBack() throws {
        let read = try builder("{ a: { $gte: 1, $lt: 9 }, b: { $gt: 1, $lte: 2 } }")
        #expect(read.root.conditions.map(\.op) == [.betweenFromInclusive, .betweenToInclusive])
    }

    @Test("A pattern reads back as the friendliest text condition that means the same")
    func patternsReadBack() throws {
        let read = try builder(#"{ a: { $regex: "^Pug" }, b: /dog$/i, c: { $regex: "ug" }, d: { $regex: "^a.c$" } }"#)
        #expect(read.root.conditions.map(\.op) == [.beginsWith, .endsWith, .contains, .matchesRegex])
        #expect(read.root.conditions[1].ignoresCase)
    }

    @Test("What the builder has no row for becomes a custom row that writes it back exactly", arguments: [
        #"{ $expr: { $gt: ["$a", "$b"] } }"#,
        "{ a: { $elemMatch: { b: 1 } }, c: { $mod: [2, 0] } }",
        "{ a: { $gt: 1, $mod: [2, 0] } }",
        #"{ $where: "this.a > 1" }"#,
        "{ $and: 5 }",
    ])
    func customRows(text filterText: String) throws {
        let read = try builder(filterText)
        #expect(text(read.filter) == filterText)
        #expect(read.root.items.contains { $0.condition?.op == .custom })
    }

    @Test("Computed projections and text-score sorts read back as custom rows and are written back as they were")
    func customProjectionAndSort() throws {
        let read = try builder("{}", projection: "{ items: { $slice: 2 }, name: 1 }", sort: #"{ score: { $meta: "textScore" }, a: -1 }"#)
        #expect(read.projection.map { $0.custom != nil } == [true, false])
        #expect(text(read.projectionDocument ?? [:]) == "{ items: { $slice: 2 }, name: 1 }")
        #expect(text(read.sortDocument ?? [:]) == #"{ score: { $meta: "textScore" }, a: -1 }"#)
    }

    @Test("Reading the query bar again keeps the rows that didn't change, IDs and all, and the rows switched off")
    func readingKeepsIDs() throws {
        var current = try builder(#"{ status: "A", qty: { $lt: 30 } }"#)
        let statusID = try #require(current.root.conditions.first?.id)
        current.add(Condition(field: "off", op: .exists, isEnabled: false))
        let reread = current.reading(filter: try ShellSyntax.parseDocument(#"{ status: "A", qty: { $lt: 40 } }"#), projection: nil, sort: nil)
        #expect(reread.root.conditions.first?.id == statusID)
        #expect(reread.root.conditions.map(\.field) == ["status", "qty", "off"])
        #expect(text(reread.filter) == #"{ status: "A", qty: { $lt: 40 } }"#)
    }

    // MARK: Dragging

    @Test("Moving a condition into a group takes it out of where it was")
    func moveIntoGroup() {
        var builder = QueryBuilder()
        let first = Condition(field: "a", op: .equals, value: .int32(1))
        let second = Condition(field: "b", op: .equals, value: .int32(2))
        builder.add(first)
        builder.add(second)
        let group = builder.addGroup(.any)
        builder.move(first.id, to: group, at: 0)
        #expect(builder.root.items.count == 2)
        #expect(builder.group(group)?.items.first?.id == first.id)
        #expect(builder.location(of: first.id)?.group == group)
    }

    @Test("A group can't be moved into itself or a group inside it: catches a group vanishing on drop")
    func groupNotIntoItself() {
        var builder = QueryBuilder()
        let outer = builder.addGroup(.any)
        let inner = builder.addGroup(.all, to: outer)
        builder.move(outer, to: inner, at: 0)
        builder.move(outer, to: outer, at: 0)
        #expect(builder.group(outer) != nil)
        #expect(builder.location(of: outer)?.group == builder.root.id)
        #expect(builder.location(of: inner)?.group == outer)
    }

    @Test("Reordering within a group counts the position after taking the item out")
    func reorderWithinGroup() {
        var builder = QueryBuilder()
        let conditions = (0..<3).map { Condition(field: "f\($0)", op: .equals, value: .int32(Int32($0))) }
        for condition in conditions { builder.add(condition) }
        builder.move(conditions[0].id, to: builder.root.id, at: 2)
        #expect(builder.root.conditions.map(\.field) == ["f1", "f2", "f0"])
    }

    @Test("Removing a group removes what's in it, and the root can't be removed")
    func removing() {
        var builder = QueryBuilder()
        let group = builder.addGroup(.any)
        builder.add(Condition(field: "a"), to: group)
        builder.remove(group)
        builder.remove(builder.root.id)
        #expect(builder.root.items.isEmpty)
    }

    @Test("Duplicate puts a copy with new IDs just after the original")
    func duplicate() throws {
        var builder = QueryBuilder()
        let condition = Condition(field: "a", op: .greaterThan, value: .int32(1))
        builder.add(condition)
        builder.add(Condition(field: "b"))
        let duplicated = builder.duplicate(condition.id)
        let copy = try #require(duplicated)
        #expect(copy != condition.id)
        #expect(builder.root.conditions.map(\.field) == ["a", "a", "b"])
        let group = builder.addGroup(.any)
        builder.add(Condition(field: "x"), to: group)
        let duplicatedGroup = builder.duplicate(group)
        let groupCopy = try #require(duplicatedGroup)
        #expect(builder.group(groupCopy)?.items.first?.id != builder.group(group)?.items.first?.id)
    }

    @Test("A field dropped on a condition takes its place and keeps the operator")
    func dropOntoCondition() {
        var builder = QueryBuilder()
        let condition = Condition(field: "a", op: .greaterThan, value: .int32(1))
        builder.add(condition)
        builder.dropField("age", value: .int32(7), onto: condition.id)
        #expect(text(builder.filter) == "{ age: { $gt: 7 } }")
        let list = Condition(field: "x", op: .isOneOf, value: .array([]))
        builder.add(list)
        builder.dropField("tags", value: .string("pug"), onto: list.id)
        #expect(builder.condition(list.id)?.value == .array([.string("pug")]))
    }

    @Test("A dropped field starts as equals its value, or exists for objects, arrays and fields dropped without a value")
    func droppedFields() {
        #expect(Condition.forDroppedField("name", value: .string("Pug")).op == .equals)
        #expect(Condition.forDroppedField("address", value: .document(["city": .string("Paris")])).op == .exists)
        #expect(Condition.forDroppedField("tags", value: .array([])).op == .exists)
        #expect(Condition.forDroppedField("name", value: nil).op == .exists)
    }

    @Test("A builder saves and reads back with every value's type: catches an Int64 coming back as a Double")
    func codableKeepsTypes() throws {
        var builder = QueryBuilder()
        builder.add(Condition(field: "n", op: .equals, value: .int64(5)))
        builder.add(Condition(field: "d", op: .greaterThan, value: .decimal128(try #require(Decimal128("1.50"))), isEnabled: false))
        builder.projection.append(ProjectionField(field: "items", custom: .document(["$slice": .int32(2)])))
        builder.sortBy("n", ascending: false)
        builder.isSortEnabled = false
        let data = try JSONEncoder().encode(builder)
        let decoded = try JSONDecoder().decode(QueryBuilder.self, from: data)
        #expect(decoded == builder)
        #expect(decoded.filter == builder.filter)
    }
}
