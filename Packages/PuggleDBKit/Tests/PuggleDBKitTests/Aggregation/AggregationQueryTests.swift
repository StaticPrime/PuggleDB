import Foundation
import Testing
@testable import PuggleDBKit

/// The aggregation editor's pipeline: stages from text and back, switched-off stages, stage inputs and outputs, and
/// the stage templates.
@Suite("Aggregation editor pipeline")
struct AggregationQueryTests {
    private func query(_ text: String) throws -> AggregationQuery {
        try AggregationQuery.parse(text).query
    }

    @Test("A pasted pipeline becomes one stage per operator, each body written out: catches stages lost or merged")
    func parsesPipelines() throws {
        let query = try query(#"[{ $match: { status: "A" } }, { $group: { _id: "$cust_id", total: { $sum: "$amount" } } }, { $limit: 5 }]"#)
        #expect(query.stages.map(\.operatorName) == ["$match", "$group", "$limit"])
        #expect(query.stages[0].body == "{\n  status: \"A\"\n}")
        #expect(query.stages[2].body == "5")
        #expect(try query.pipeline() == [
            ["$match": .document(["status": .string("A")])],
            ["$group": .document(["_id": .string("$cust_id"), "total": .document(["$sum": .string("$amount")])])],
            ["$limit": .int32(5)],
        ])
    }

    @Test("An aggregate statement gives its collection, pipeline and options, whatever the call looks like",
          arguments: [
              (#"db.orders.aggregate([{ $match: {} }], { allowDiskUse: true })"#, "orders"),
              (#"db.getCollection("big orders").aggregate([{ $match: {} }], { allowDiskUse: true });"#, "big orders"),
              (#"db['orders'].aggregate( [ { $match: {} } ] , { allowDiskUse: true } )"#, "orders"),
          ])
    func parsesStatements(_ text: String, _ collection: String) throws {
        let parsed = try AggregationQuery.parse(text)
        #expect(parsed.collection == collection)
        #expect(parsed.query.stages.map(\.operatorName) == ["$match"])
        #expect(parsed.query.options.allowDiskUse == true)
    }

    @Test("Strings, regular expressions and comments with brackets and commas don't confuse the call's arguments")
    func argumentsSkipLiterals() throws {
        let parsed = try AggregationQuery.parse(#"db.notes.aggregate([{ $match: { text: "a), (b", re: /[,)]/ } }] /* , { allowDiskUse: true } */)"#)
        #expect(parsed.query.stages.count == 1)
        #expect(parsed.query.options == AggregateOptions())
        #expect(try parsed.query.pipeline().first?["$match"]?.documentValue?["text"] == .string("a), (b"))
    }

    @Test("Text that isn't a pipeline says so", arguments: ["db.orders.find({})", "[{ $match: {} }, 5]", "[{ match: {} }]", "db.x.aggregate([{ $match: {} }]"])
    func refusesNonPipelines(_ text: String) {
        #expect(throws: PipelineParseError.self) { try AggregationQuery.parse(text) }
    }

    @Test("Switched-off stages are left out, and a stage's input stops before it: catches a stage's own output shown as its input")
    func stageInputsAndOutputs() throws {
        var query = try query(#"[{ $match: { a: 1 } }, { $sort: { b: 1 } }, { $limit: 3 }]"#)
        query.stages[1].isEnabled = false
        #expect(try query.pipeline().map { $0.keys.first } == ["$match", "$limit"])
        #expect(try query.pipeline(through: 2, including: false).map { $0.keys.first } == ["$match"])
        #expect(try query.pipeline(through: 2, including: true).map { $0.keys.first } == ["$match", "$limit"])
        #expect(try query.pipeline(through: 0, including: false).isEmpty)
    }

    @Test("A stage that doesn't read names itself and where: catches the whole pipeline refused without saying which stage")
    func stageProblems() throws {
        var query = try query(#"[{ $match: { a: 1 } }, { $limit: 3 }]"#)
        query.stages[1].body = "{ broken: }"
        query.stages.append(PipelineStage(operatorName: "", body: "{}"))
        #expect(query.problems.count == 2)
        #expect(query.problems[query.stages[1].id]?.utf16Offset != nil)
        #expect(throws: PipelineStageError.self) { try query.pipeline() }
        #expect(try query.pipeline(through: 0).count == 1)
    }

    @Test("A pipeline's text and shell statement read back as the same pipeline and options")
    func roundTrips() throws {
        var query = try query(#"[{ $match: { at: ISODate("2026-01-02T03:04:05.006Z"), n: NumberLong(5) } }, { $out: "copy" }]"#)
        query.options = AggregateOptions(allowDiskUse: true, collation: ["locale": .string("fr")], hint: .indexName("at_1"))
        let statement = try query.shellStatement(collection: "events")
        let parsed = try AggregationQuery.parse(statement)
        #expect(parsed.collection == "events")
        #expect(try parsed.query.pipeline() == query.pipeline())
        #expect(parsed.query.options == query.options)
        #expect(try AggregationQuery.parse(query.text()).query.pipeline() == query.pipeline())
        #expect(query.writes)
    }

    @Test("A find becomes $match, $sort, $skip, $limit and $project, with its hint and collation as options")
    func fromFind() throws {
        let spec = QuerySpec(filter: ["a": .int32(1)], projection: ["a": .int32(1)], sort: ["b": .int32(-1)], skip: 10, limit: 5,
                             hint: .indexName("b_1"), collation: ["locale": .string("en")])
        let query = AggregationQuery(find: spec)
        #expect(query.stages.map(\.operatorName) == ["$match", "$sort", "$skip", "$limit", "$project"])
        #expect(try query.pipeline()[2] == ["$skip": .int32(10)])
        #expect(query.options.hint == .indexName("b_1") && query.options.collation == ["locale": .string("en")])
        #expect(AggregationQuery(find: QuerySpec()).stages.map(\.operatorName) == ["$match"])
    }

    @Test("Every stage template reads as shell syntax: catches a new stage that starts out broken")
    func templatesParse() throws {
        for stageOperator in StageOperators.all {
            for template in stageOperator.templates {
                let stage = PipelineStage(operatorName: stageOperator.name, body: template.body)
                #expect(throws: Never.self, "\(stageOperator.name) – \(template.title)") { try stage.document() }
            }
        }
        #expect(StageOperators.named("lookup")?.templates.count == 3)
        #expect(StageOperators.named("$out")?.writes == true)
        #expect(Set(StageOperators.all.map(\.name)).count == StageOperators.all.count)
    }

    @Test("Saved and read back, an aggregation keeps its stages, switches, names and options")
    func codable() throws {
        var query = try query(#"[{ $match: { at: ISODate("2026-01-02T03:04:05.006Z") } }]"#)
        query.stages[0].name = "Recent"
        query.stages.append(PipelineStage(operatorName: "$limit", body: "3", isEnabled: false))
        query.options = AggregateOptions(allowDiskUse: false, collation: ["locale": .string("fr"), "strength": .int32(2)], hint: .keyPattern(["at": .int32(-1)]), maxTimeMS: 0, comment: "pug")
        let data = try JSONEncoder().encode(query)
        #expect(try JSONDecoder().decode(AggregationQuery.self, from: data) == query)
    }
}
