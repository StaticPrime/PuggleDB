import Foundation
import Testing
@testable import PuggleDBKit

/// The operations the builder’s UI uses (adding, moving, grouping, ungrouping, wrapping, duplicating and removing
/// clauses; the pipeline’s steps and reducers), tested without a UI.
@Suite("Redis query builder editing", .timeLimit(.minutes(1)))
struct RedisQueryBuilderEditingTests {
    private typealias F = RedisQueryBuilderFixtures

    @Test("A field dropped on the canvas starts with its type’s condition, and the first vector field makes the vector search",
          arguments: [("name", "text"), ("breed", "tag"), ("age", "numeric"), ("location", "geo"), ("area", "geoShape"), ("personality", "vector")])
    func defaults(_ field: String, _ kind: String) {
        var builder = RedisQueryBuilder(index: "idx:dogs")
        let id = builder.drop(F.field(field))
        if kind == "vector" {
            #expect(id == nil)
            #expect(builder.vectorSearch?.field == "personality")
            #expect(builder.vectorSearch?.vector.dimensions == 8)
            #expect(builder.vectorSearch?.k == 10)
            let range = builder.drop(F.field("personality"))
            guard case .vectorRange(let condition) = builder.clause(range!)?.condition else { Issue.record("Expected a vector range"); return }
            #expect(condition.vector.dimensions == 8 && condition.vector.dataType == .float32)
            return
        }
        let clause = builder.clause(id!)
        #expect(clause?.field == field)
        switch (kind, clause?.condition) {
        case ("text", .text(let match)?): #expect(match.mode == .words && match.text.isEmpty)
        case ("tag", .tag(let match)?): #expect(match.values.isEmpty)
        case ("numeric", .numeric(let range)?): #expect(range == RedisQueryBuilderRange())
        case ("geo", .geo(let radius)?): #expect(radius.longitude == nil && radius.unit == .kilometers)
        case ("geoShape", .geoShape(let shape)?): #expect(shape.relation == .within && shape.wkt.isEmpty)
        default: Issue.record("Unexpected condition \(String(describing: clause?.condition)) for \(kind)")
        }
        #expect(builder.addClause(for: nil) != id)
        #expect(builder.root.items.count == 2)
    }

    @Test("Sorting offers the SORTABLE fields and the vector search’s distance; missing and empty values only where the field indexes them")
    func choices() {
        var builder = RedisQueryBuilder(index: "i")
        #expect(builder.sortChoices(fields: F.fields) == ["name", "breed", "age"])
        builder.setVectorSearch(field: F.field("personality"))
        builder.vectorSearch?.scoreAlias = "distance"
        #expect(builder.sortChoices(fields: F.fields) == ["name", "breed", "age", "distance"])
        #expect(RedisQueryBuilder.conditionChoices(for: F.field("story")).count == 1)
        #expect(RedisQueryBuilder.conditionChoices(for: F.field("kind")) == [.tag(RedisQueryBuilderTagMatch()), .empty(.tag), .missing])
        #expect(RedisQueryBuilder.conditionChoices(for: F.field("title")).last == .missing)
    }

    @Test("Moving counts the target index before the move, and a group can’t go inside itself: catches an item landing one place off")
    func moving() {
        var builder = RedisQueryBuilder(index: "i")
        let a = builder.add(F.text("name", "a"))
        let b = builder.add(F.text("name", "b"))
        let c = builder.add(F.text("name", "c"))
        builder.move(a, to: builder.root.id, at: 3)
        #expect(builder.root.items.map(\.id) == [b, c, a])
        builder.move(a, to: builder.root.id, at: 0)
        #expect(builder.root.items.map(\.id) == [a, b, c])
        let group = builder.addGroup(.any)
        builder.move(b, to: group, at: 0)
        builder.move(c, to: group, at: 0)
        #expect(builder.group(group)?.items.map(\.id) == [c, b])
        #expect(builder.location(of: b)?.group == group)
        let inner = builder.addGroup(.all, to: group)
        builder.move(group, to: inner, at: 0)
        #expect(builder.location(of: group)?.group == builder.root.id)
        builder.moveUp(b)
        #expect(builder.group(group)?.items.map(\.id) == [b, c, inner])
        builder.moveDown(b)
        builder.moveDown(b)
        builder.moveDown(b)
        #expect(builder.group(group)?.items.map(\.id) == [c, inner, b])
        builder.moveUp(a)
        #expect(builder.root.items.first?.id == a)
    }

    @Test("Group Selected puts items in a new group where the first was, even from different groups: catches items lost or duplicated")
    func grouping() {
        var builder = RedisQueryBuilder(index: "i")
        let a = builder.add(F.text("name", "a"))
        let any = builder.addGroup(.any)
        let b = builder.add(F.text("name", "b"), to: any)
        let c = builder.add(F.text("name", "c"), to: any)
        let d = builder.add(F.text("name", "d"))
        let grouped = builder.groupItems([d, b, a], match: .any)
        #expect(grouped != nil)
        #expect(builder.root.items.map(\.id) == [grouped!, any])
        #expect(builder.group(grouped!)?.items.map(\.id) == [a, b, d])
        #expect(builder.group(any)?.items.map(\.id) == [c])
        #expect(builder.groupItems([builder.root.id]) == nil)
        let outer = builder.groupItems([grouped!, a])
        #expect(builder.group(outer!)?.items.map(\.id) == [grouped!])
        #expect(builder.group(grouped!)?.items.count == 3)
    }

    @Test("Dropping on another clause’s edge wraps both in a group, and Ungroup puts a group’s items back in its place")
    func wrappingAndUngrouping() {
        var builder = RedisQueryBuilder(index: "i")
        let a = builder.add(F.text("name", "a"))
        let b = builder.add(F.text("name", "b"))
        let c = builder.add(F.text("name", "c"))
        let wrapped = builder.wrap(c, with: a, before: true, match: .any)
        #expect(builder.root.items.map(\.id) == [wrapped!, b])
        #expect(builder.group(wrapped!)?.items.map(\.id) == [c, a])
        #expect(builder.group(wrapped!)?.match == .any)
        #expect(builder.wrap(a, with: a) == nil)
        #expect(builder.wrap(wrapped!, with: c) == nil)
        builder.ungroup(wrapped!)
        #expect(builder.root.items.map(\.id) == [c, a, b])
        builder.ungroup(builder.root.id)
        #expect(builder.root.items.count == 3)
    }

    @Test("Duplicate copies with new IDs after the original, Remove takes anything out, and Clear keeps the index and options")
    func duplicateRemoveClear() {
        var builder = RedisQueryBuilder(index: "i")
        let group = builder.addGroup(.any)
        let a = builder.add(F.tag("size", ["small"]), to: group)
        let copy = builder.duplicate(group)!
        #expect(builder.root.items.map(\.id) == [group, copy])
        #expect(builder.group(copy)?.items.first?.id != a)
        #expect(builder.group(copy)?.items.first?.clause?.condition == builder.clause(a)?.condition)
        builder.updateClause(a) { $0.isNegated = true }
        #expect(builder.clause(a)?.isNegated == true)
        builder.updateGroup(group) { $0.weight = 2 }
        #expect(builder.group(group)?.weight == 2)
        builder.remove(a)
        #expect(builder.group(group)?.items.isEmpty == true)
        builder.remove(builder.root.id)
        #expect(builder.root.items.isEmpty)
        builder.add(F.text(nil, "nap"))
        builder.setVectorSearch(field: F.field("personality"), k: 3)
        builder.options.limit = 5
        let rootID = builder.root.id
        builder.clear()
        #expect(builder.isEmpty && builder.root.id == rootID && builder.options.limit == 5)
    }

    @Test("Changing the vector search’s field keeps its vector when the new field takes the same vectors")
    func vectorField() {
        var builder = RedisQueryBuilder(index: "i")
        builder.setVectorSearch(field: F.field("personality"), k: 4)
        builder.vectorSearch?.vector.source = .numbers(F.personality)
        builder.setVectorSearch(field: RedisQueryBuilderField(name: "other", type: .vector,
                                                              vector: RedisIndexVectorOptions(dataType: .float32, dimensions: 8)))
        #expect(builder.vectorSearch?.vector.bytes != nil && builder.vectorSearch?.field == "other" && builder.vectorSearch?.k == 4)
        builder.setVectorSearch(field: F.field("mood"))
        #expect(builder.vectorSearch?.vector.bytes == nil && builder.vectorSearch?.vector.dataType == .float16)
    }

    @Test("Pipeline steps move as a list’s drag and drop moves them, and reducers are edited in their GROUPBY: catches onMove offsets mishandled")
    func pipeline() {
        var builder = RedisQueryBuilder(index: "i", mode: .aggregate)
        let load = builder.addStep(.load(RedisAggregateLoad(fields: [RedisAggregateLoadField(property: "name")])))
        let group = builder.addStep(.groupBy(RedisAggregateGroupBy(properties: ["size"])))
        let sort = builder.addStep(.sortBy(RedisAggregateSortBy(keys: [RedisAggregateSortKey(property: "n")])))
        let limit = builder.addStep(.limit(offset: 0, count: 5), at: 0)
        #expect(builder.pipeline.map(\.id) == [limit, load, group, sort])
        builder.moveSteps(fromOffsets: IndexSet(integer: 0), toOffset: 4)
        #expect(builder.pipeline.map(\.id) == [load, group, sort, limit])
        builder.moveSteps(fromOffsets: IndexSet([2, 3]), toOffset: 0)
        #expect(builder.pipeline.map(\.id) == [sort, limit, load, group])
        builder.moveStep(sort, by: 1)
        #expect(builder.pipeline.map(\.id) == [limit, sort, load, group])
        builder.moveStep(limit, by: -1)
        #expect(builder.pipeline.first?.id == limit)
        let count = builder.addReducer(RedisAggregateReducer(function: .count, alias: "n"), toStep: group)
        #expect(count != nil)
        #expect(builder.addReducer(RedisAggregateReducer(function: .count), toStep: load) == nil)
        builder.updateReducer(count!) { $0.alias = "dogs" }
        guard case .groupBy(let grouped) = builder.pipeline.last?.operation else { Issue.record("Expected the GROUPBY last"); return }
        #expect(grouped.reducers.first?.alias == "dogs")
        builder.removeReducer(count!)
        builder.updateStep(limit) { $0.isEnabled = false }
        #expect(builder.pipeline.first?.isEnabled == false)
        builder.removeStep(limit)
        #expect(builder.pipeline.count == 3)
    }

    @Test("The properties rows have after each step follow LOAD, APPLY and GROUPBY: catches properties offered after a GROUPBY dropped them")
    func properties() {
        var builder = RedisQueryBuilder(index: "i", mode: .aggregate)
        builder.addStep(.load(RedisAggregateLoad(fields: [RedisAggregateLoadField(property: "story"), RedisAggregateLoadField(property: "$.a", alias: "a")])))
        builder.addStep(.apply(RedisAggregateApply(expression: "@age*7", alias: "years")))
        builder.addStep(.groupBy(RedisAggregateGroupBy(properties: ["size"], reducers: [RedisAggregateReducer(function: .count, alias: "n")])))
        let fields = F.fields
        #expect(builder.properties(beforeStep: 0, fields: fields) == ["name", "breed", "age"])
        #expect(builder.properties(beforeStep: 2, fields: fields) == ["name", "breed", "age", "story", "a", "years"])
        #expect(builder.properties(beforeStep: 3, fields: fields) == ["size", "n"])
    }
}
