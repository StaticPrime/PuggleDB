import Foundation
import Testing
@testable import PuggleDBKit

/// Joins as `$lookup` and `$unwind`: each kind of ON, where WHERE's conditions go, and how joined fields come out.
@Suite("SQL translation: joins")
struct SQLJoinTranslationTests {
    @Test("An equality ON is localField and foreignField; INNER JOIN unwinds away rows without a match; WHERE on FROM's collection goes first")
    func innerJoin() throws {
        #expect(try SQLTest.pipeline("SELECT o.orderNumber, c.name, c.email FROM orders o JOIN customers c ON o.customerId = c._id WHERE o.total > 100 AND c.vip = true") == [
            "{ $match: { total: { $gt: 100 } } }",
            #"{ $lookup: { from: "customers", localField: "customerId", foreignField: "_id", as: "c" } }"#,
            #"{ $unwind: "$c" }"#,
            #"{ $match: { "c.vip": true } }"#,
            #"{ $project: { _id: 0, orderNumber: 1, "c.name": 1, "c.email": 1 } }"#,
        ])
        // The sides may be either way round, and INNER is optional.
        #expect(try SQLTest.pipeline("SELECT * FROM orders o INNER JOIN customers c ON c._id = o.customerId") == [
            #"{ $lookup: { from: "customers", localField: "customerId", foreignField: "_id", as: "c" } }"#,
            #"{ $unwind: "$c" }"#,
        ])
    }

    @Test("LEFT JOIN keeps rows without a match, preserving them in $unwind")
    func leftJoin() throws {
        #expect(try SQLTest.pipeline("SELECT o.orderNumber, c.name FROM orders o LEFT OUTER JOIN customers c ON o.customerId = c._id") == [
            #"{ $lookup: { from: "customers", localField: "customerId", foreignField: "_id", as: "c" } }"#,
            #"{ $unwind: { path: "$c", preserveNullAndEmptyArrays: true } }"#,
            #"{ $project: { _id: 0, orderNumber: 1, "c.name": 1 } }"#,
        ])
    }

    @Test("When neither side is _id, the joined collection's nulls are left out, since in SQL NULL matches nothing: catches orders without an email joined to customers without one")
    func equalityOfNullableFields() throws {
        #expect(try SQLTest.pipeline("SELECT * FROM orders o LEFT JOIN customers c ON o.customerEmail = c.email") == [
            #"{ $lookup: { from: "customers", localField: "customerEmail", foreignField: "email", pipeline: [{ $match: { email: { $ne: null } } }], as: "c" } }"#,
            #"{ $unwind: { path: "$c", preserveNullAndEmptyArrays: true } }"#,
        ])
    }

    @Test("Without an alias, a joined collection's fields go under its name")
    func noAliases() throws {
        #expect(try SQLTest.pipeline("SELECT orders.total, customers.name FROM orders JOIN customers ON orders.customerId = customers._id") == [
            #"{ $lookup: { from: "customers", localField: "customerId", foreignField: "_id", as: "customers" } }"#,
            #"{ $unwind: "$customers" }"#,
            #"{ $project: { _id: 0, total: 1, "customers.name": 1 } }"#,
        ])
    }

    @Test("Any other ON is a pipeline with the earlier collections' fields in let, guarded for NULL")
    func pipelineJoins() throws {
        #expect(try SQLTest.pipeline("SELECT a.name, b.name FROM pets a JOIN pets b ON a.owner.customerId = b.owner.customerId AND a._id <> b._id") == [
            #"{ $lookup: { from: "pets", let: { owner_customerId: "$owner.customerId", id: "$_id" }, pipeline: [{ $match: { $expr: { $and: [{ $eq: ["$$owner_customerId", "$owner.customerId"] }, { $gt: ["$$owner_customerId", null] }, { $ne: ["$$id", "$_id"] }, { $gt: ["$$id", null] }, { $gt: ["$_id", null] }] } } }], as: "b" } }"#,
            #"{ $unwind: "$b" }"#,
            #"{ $project: { _id: 0, name: 1, "b.name": 1 } }"#,
        ])
        // The joined collection's own conditions stay query operators in the pipeline.
        #expect(try SQLTest.pipeline("SELECT * FROM orders o LEFT JOIN customers c ON o.customerId = c._id AND c.vip AND c.loyalty.points > 100") == [
            #"{ $lookup: { from: "customers", let: { customerId: "$customerId" }, pipeline: [{ $match: { vip: true, "loyalty.points": { $gt: 100 }, $expr: { $and: [{ $eq: ["$$customerId", "$_id"] }, { $gt: ["$$customerId", null] }] } } }], as: "c" } }"#,
            #"{ $unwind: { path: "$c", preserveNullAndEmptyArrays: true } }"#,
        ])
        #expect(try SQLTest.pipeline("SELECT * FROM orders o JOIN products p ON o.total >= p.price * 10") == [
            #"{ $lookup: { from: "products", let: { total: "$total" }, pipeline: [{ $match: { $expr: { $and: [{ $gte: ["$$total", { $multiply: ["$price", 10] }] }, { $gt: [{ $multiply: ["$price", 10] }, null] }] } } }], as: "p" } }"#,
            #"{ $unwind: "$p" }"#,
        ])
    }

    @Test("CROSS JOIN is a pipeline with no condition; WHERE on the joined collection comes after it")
    func crossJoin() throws {
        #expect(try SQLTest.pipeline("SELECT * FROM orders o CROSS JOIN products p WHERE p.category = 'Toys'") == [
            #"{ $lookup: { from: "products", pipeline: [], as: "p" } }"#,
            #"{ $unwind: "$p" }"#,
            #"{ $match: { "p.category": "Toys" } }"#,
        ])
    }

    @Test("A comma join takes WHERE's conditions that relate it to the collections before it as its ON: catches every pair of documents joined, then filtered")
    func commaJoins() throws {
        #expect(try SQLTest.pipeline("SELECT o.orderNumber, c.name FROM orders o, customers c WHERE o.customerId = c._id AND o.total > 50") == [
            "{ $match: { total: { $gt: 50 } } }",
            #"{ $lookup: { from: "customers", localField: "customerId", foreignField: "_id", as: "c" } }"#,
            #"{ $unwind: "$c" }"#,
            #"{ $project: { _id: 0, orderNumber: 1, "c.name": 1 } }"#,
        ])
        #expect(try SQLTest.pipeline("SELECT * FROM a, b WHERE b.kind = 'x' AND a.n < b.n") == [
            #"{ $lookup: { from: "b", let: { n: "$n" }, pipeline: [{ $match: { kind: "x", $expr: { $and: [{ $lt: ["$$n", "$n"] }, { $gt: ["$$n", null] }] } } }], as: "b" } }"#,
            #"{ $unwind: "$b" }"#,
        ])
        #expect(try SQLTest.pipeline("SELECT * FROM a, b") == [#"{ $lookup: { from: "b", pipeline: [], as: "b" } }"#, #"{ $unwind: "$b" }"#])
        // A query document names fields as the joined documents hold them, so it stays after the join.
        #expect(try SQLTest.pipeline(#"SELECT * FROM a, b WHERE a.x = b.x AND { "b.kind": "y" }"#) == [
            #"{ $lookup: { from: "b", localField: "x", foreignField: "x", pipeline: [{ $match: { x: { $ne: null } } }], as: "b" } }"#,
            #"{ $unwind: "$b" }"#,
            #"{ $match: { "b.kind": "y" } }"#,
        ])
        #expect(try SQLTest.pipeline(#"SELECT * FROM a JOIN b ON a.x = b.x AND { kind: "y" }"#) == [
            #"{ $lookup: { from: "b", let: { x: "$x" }, pipeline: [{ $match: { kind: "y", $expr: { $and: [{ $eq: ["$$x", "$x"] }, { $gt: ["$$x", null] }] } } }], as: "b" } }"#,
            #"{ $unwind: "$b" }"#,
        ])
    }

    @Test("Joins run in order, each ON able to use the collections before it; a self-join works with aliases")
    func severalJoins() throws {
        #expect(try SQLTest.pipeline("SELECT p.name FROM appointments a JOIN pets p ON a.petId = p._id LEFT JOIN customers c ON p.owner.customerId = c._id WHERE c.vip") == [
            #"{ $lookup: { from: "pets", localField: "petId", foreignField: "_id", as: "p" } }"#,
            #"{ $unwind: "$p" }"#,
            #"{ $lookup: { from: "customers", localField: "p.owner.customerId", foreignField: "_id", as: "c" } }"#,
            #"{ $unwind: { path: "$c", preserveNullAndEmptyArrays: true } }"#,
            #"{ $match: { "c.vip": true } }"#,
            #"{ $project: { _id: 0, "p.name": 1 } }"#,
        ])
    }

    @Test("With joins, * is the whole joined document; x.* is one collection's; partly selected joined collections are cut down to what's selected")
    func stars() throws {
        let join = "FROM orders o JOIN customers c ON o.customerId = c._id"
        let lookup = [#"{ $lookup: { from: "customers", localField: "customerId", foreignField: "_id", as: "c" } }"#, #"{ $unwind: "$c" }"#]
        #expect(try SQLTest.pipeline("SELECT * \(join)") == lookup)
        #expect(try SQLTest.pipeline("SELECT o.*, c.* \(join)") == lookup)
        #expect(try SQLTest.pipeline("SELECT o.* \(join)") == lookup + [#"{ $unset: "c" }"#])
        #expect(try SQLTest.pipeline("SELECT c.* \(join)") == lookup + ["{ $project: { _id: 0, c: 1 } }"])
        #expect(try SQLTest.pipeline("SELECT o.*, c.name \(join)") == lookup + [#"{ $replaceWith: { $mergeObjects: ["$$ROOT", { c: { name: "$c.name" } }] } }"#])
        #expect(try SQLTest.pipeline("SELECT o.*, c.name AS customer \(join)") == lookup + [#"{ $set: { customer: "$c.name" } }"#, #"{ $unset: "c" }"#])
        #expect(try SQLTest.pipeline("SELECT c.*, o.total \(join)") == lookup + ["{ $project: { _id: 0, c: 1, total: 1 } }"])
    }

    @Test("Grouping over a join groups by joined fields, which come out nested as selected")
    func groupingJoins() throws {
        #expect(try SQLTest.pipeline("SELECT c.name, COUNT(*) AS orders FROM orders o JOIN customers c ON o.customerId = c._id GROUP BY c.name ORDER BY orders DESC") == [
            #"{ $lookup: { from: "customers", localField: "customerId", foreignField: "_id", as: "c" } }"#,
            #"{ $unwind: "$c" }"#,
            #"{ $group: { _id: "$c.name", orders: { $sum: 1 } } }"#,
            "{ $sort: { orders: -1 } }",
            #"{ $project: { _id: 0, "c.name": "$_id", orders: "$orders" } }"#,
        ])
    }

    @Test("A query document in WHERE waits for the joins its fields name, or for all of them when it can't tell")
    func documentsInJoins() throws {
        #expect(try SQLTest.pipeline(#"SELECT * FROM orders o JOIN customers c ON o.customerId = c._id WHERE { status: "paid" } AND { "c.vip": true }"#) == [
            #"{ $match: { status: "paid" } }"#,
            #"{ $lookup: { from: "customers", localField: "customerId", foreignField: "_id", as: "c" } }"#,
            #"{ $unwind: "$c" }"#,
            #"{ $match: { "c.vip": true } }"#,
        ])
    }
}
