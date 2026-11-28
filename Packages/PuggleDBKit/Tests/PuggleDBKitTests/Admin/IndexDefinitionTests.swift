import Foundation
import Testing
@testable import PuggleDBKit

/// Indexes as the Add and Edit Index sheets edit them: read from `listIndexes`, written for `createIndexes`, named,
/// checked and compared.
@Suite("Index definitions")
struct IndexDefinitionTests {
    private static func definition(_ text: String) throws -> IndexDefinition {
        IndexDefinition(document: try SampleTest.document(text))
    }

    private static func fields(_ definition: IndexDefinition) -> [String] {
        definition.fields.map { "\($0.path) \($0.kind.rawValue)" }
    }

    /// `listIndexes` entries as MongoDB 8.0.38 listed them, and what each must be written back as.
    private static let roundTrips: [(listed: String, written: String)] = [
        (#"{ v: 2, key: { a: 1, b: -1 }, name: "a_1_b_-1" }"#, #"{ key: { a: 1, b: -1 }, name: "a_1_b_-1", collation: { locale: "simple" } }"#),
        (#"{ v: 2, key: { d: 1.0, e: -1.5 }, name: "dbl" }"#, #"{ key: { d: 1, e: -1 }, name: "dbl", collation: { locale: "simple" } }"#),
        (#"{ v: 2, key: { f: NumberLong(1) }, name: "lng" }"#, #"{ key: { f: 1 }, name: "lng", collation: { locale: "simple" } }"#),
        (#"""
         { v: 2, key: { _fts: "text", _ftsx: 1 }, name: "title_text_body_text", weights: { body: 1, title: 10 }, default_language: "english",
           language_override: "lang", textIndexVersion: 3 }
         """#, #"""
         { key: { body: "text", title: "text" }, name: "title_text_body_text", collation: { locale: "simple" }, weights: { body: 1, title: 10 },
           default_language: "english", language_override: "lang", textIndexVersion: 3 }
         """#),
        (#"""
         { v: 2, key: { a: 1, _fts: "text", _ftsx: 1, b: -1 }, name: "pre_suf", weights: { t: 1, u: 3 }, default_language: "english",
           language_override: "language", textIndexVersion: 2 }
         """#, #"""
         { key: { a: 1, t: "text", u: "text", b: -1 }, name: "pre_suf", collation: { locale: "simple" }, weights: { t: 1, u: 3 },
           default_language: "english", language_override: "language", textIndexVersion: 2 }
         """#),
        (#"""
         { v: 2, key: { _fts: "text", _ftsx: 1 }, name: "wt", weights: { "$**": 1 }, default_language: "english", language_override: "language",
           textIndexVersion: 3 }
         """#, #"""
         { key: { "$**": "text" }, name: "wt", collation: { locale: "simple" }, default_language: "english", language_override: "language",
           textIndexVersion: 3 }
         """#),
        (#"{ v: 2, key: { "$**": 1 }, name: "$**_1", wildcardProjection: { a: 1, b: 1 } }"#,
         #"{ key: { "$**": 1 }, name: "$**_1", collation: { locale: "simple" }, wildcardProjection: { a: 1, b: 1 } }"#),
        (#"{ v: 2, key: { "meta.$**": 1 }, name: "meta.$**_1" }"#, #"{ key: { "meta.$**": 1 }, name: "meta.$**_1", collation: { locale: "simple" } }"#),
        (#"{ v: 2, key: { "$**": -1 }, name: "$**_-1" }"#, #"{ key: { "$**": -1 }, name: "$**_-1", collation: { locale: "simple" } }"#),
        (#"{ v: 2, key: { loc: "2d" }, name: "loc_2d", bits: 20, min: -500, max: 500 }"#,
         #"{ key: { loc: "2d" }, name: "loc_2d", collation: { locale: "simple" }, min: -500, max: 500, bits: 20 }"#),
        (#"{ v: 2, key: { geo: "2dsphere" }, name: "geo_2dsphere", "2dsphereIndexVersion": 3 }"#,
         #"{ key: { geo: "2dsphere" }, name: "geo_2dsphere", collation: { locale: "simple" }, "2dsphereIndexVersion": 3 }"#),
        (#"{ v: 2, key: { h: "hashed" }, name: "h_hashed" }"#, #"{ key: { h: "hashed" }, name: "h_hashed", collation: { locale: "simple" } }"#),
        (#"{ v: 2, key: { when: 1 }, name: "when_1", expireAfterSeconds: 3600 }"#,
         #"{ key: { when: 1 }, name: "when_1", expireAfterSeconds: 3600, collation: { locale: "simple" } }"#),
        (#"""
         { v: 2, key: { u: 1 }, name: "u_1", unique: true, hidden: true, partialFilterExpression: { u: { $exists: true } },
           expireAfterSeconds: 60, collation: { locale: "fr", caseLevel: false, strength: 2, version: "57.1" } }
         """#, #"""
         { key: { u: 1 }, name: "u_1", unique: true, hidden: true, expireAfterSeconds: 60, partialFilterExpression: { u: { $exists: true } },
           collation: { locale: "fr", caseLevel: false, strength: 2, version: "57.1" } }
         """#),
        (#"{ v: 2, key: { s: -1 }, name: "s_-1", unique: true, sparse: true }"#,
         #"{ key: { s: -1 }, name: "s_-1", unique: true, sparse: true, collation: { locale: "simple" } }"#),
        (#"{ v: 2, key: { s: 1 }, name: "s_1", storageEngine: { wiredTiger: { configString: "block_compressor=zlib" } }, ns: "db.c", background: true }"#,
         #"{ key: { s: 1 }, name: "s_1", collation: { locale: "simple" }, storageEngine: { wiredTiger: { configString: "block_compressor=zlib" } } }"#),
    ]

    @Test("Every kind of index reads from its listing and writes back what makes the same index: catches a text index sent as _fts")
    func roundTrips() throws {
        for (listed, written) in Self.roundTrips {
            let definition = try Self.definition(listed)
            #expect(definition.document == (try SampleTest.document(written)), "\(listed)")
            // Reading what's written gives the same definition again.
            let again = IndexDefinition(document: definition.document)
            #expect(again.document == definition.document)
            #expect(IndexDefinition.change(from: definition, to: again) == .none)
        }
    }

    @Test("An index listed without a collation is written back with the simple one, a new index without one gets the collection's: catches a rebuild that makes a unique index case-insensitive")
    func collations() throws {
        let listed = try Self.definition(#"{ v: 2, key: { email: 1 }, name: "email_1", unique: true }"#)
        #expect(listed.collation == nil)
        #expect(listed.properties == ["unique"])
        #expect(listed.document["collation"] == .document(["locale": .string("simple")]))
        let inherited = try Self.definition(#"{ v: 2, key: { name: 1 }, name: "name_1", collation: { locale: "en", strength: 2 } }"#)
        #expect(inherited.document["collation"] == .document(["locale": .string("en"), "strength": .int32(2)]))
        #expect(IndexDefinition(fields: [.init(path: "email")]).document["collation"] == nil)
        // A text or 2d index takes the simple collation, though no other.
        let text = try Self.definition(#"{ v: 2, key: { _fts: "text", _ftsx: 1 }, name: "t_text", weights: { t: 1 } }"#)
        #expect(text.problems.isEmpty)
        var explicit = IndexDefinition(fields: [.init(path: "t", kind: .text)])
        explicit.collation = ["locale": .string("simple")]
        #expect(explicit.problems.isEmpty)
    }

    @Test("Key values of any numeric type read as directions, text fields come from weights in their place, and options read as properties")
    func reading() throws {
        let compound = try Self.definition(#"{ v: 2, key: { a: NumberDecimal("2"), b: -0.5 }, name: "a_2_b_-0.5" }"#)
        #expect(Self.fields(compound) == ["a ascending", "b descending"])
        #expect(compound.name == "a_2_b_-0.5")
        let text = try Self.definition(#"{ v: 2, key: { a: 1, _fts: "text", _ftsx: 1, b: -1 }, name: "x", weights: { t: 1, u: 3 } }"#)
        #expect(Self.fields(text) == ["a ascending", "t text", "u text", "b descending"])
        #expect(text.weights == ["t": .int32(1), "u": .int32(3)])
        let sphere = try Self.definition(#"{ v: 2, key: { geo: "2dsphere" }, name: "geo_2dsphere", "2dsphereIndexVersion": 3 }"#)
        #expect(sphere.sphereIndexVersion == 3)
        #expect(sphere.name.isEmpty)
        #expect(sphere.effectiveName == "geo_2dsphere")
        let flat = try Self.definition(#"{ v: 2, key: { loc: "2d" }, name: "loc_2d", bits: 20, min: -500, max: 500.5 }"#)
        #expect(flat.min == -500)
        #expect(flat.max == 500.5)
        #expect(flat.bits == 20)
        let wildcard = try Self.definition(#"{ v: 2, key: { "$**": 1 }, name: "$**_1", wildcardProjection: { a: 0 } }"#)
        #expect(Self.fields(wildcard) == ["$** wildcard"])
        #expect(wildcard.wildcardProjection == ["a": .int32(0)])
        let options = try Self.definition(#"{ v: 2, key: { u: 1 }, name: "custom", unique: 1, sparse: false, hidden: true, expireAfterSeconds: 10.5 }"#)
        #expect(options.isUnique && !options.isSparse && options.isHidden)
        #expect(options.expireAfterSeconds == 10)
        #expect(options.name == "custom")
        #expect(options.otherOptions.isEmpty)
    }

    @Test("A clustered index reads as Clustered and can't be edited, and its options stay as they were")
    func clustered() throws {
        let clustered = try Self.definition(#"{ v: 2, key: { _id: 1 }, name: "_id_", unique: true, clustered: true }"#)
        #expect(clustered.typeDescription == "Clustered")
        #expect(clustered.problems == ["A clustered index can’t be changed: it’s how the collection keeps its documents in order."])
        #expect(clustered.otherOptions == ["clustered": .bool(true)])
    }

    @Test("An index kind this version doesn't know is written back as it was and can't be edited: catches a future index rebuilt as ascending")
    func unknownKind() throws {
        let unknown = try Self.definition(#"{ v: 2, key: { "$**": "columnstore" }, name: "columnstore" }"#)
        #expect(unknown.document == (try SampleTest.document(#"{ key: { "$**": "columnstore" }, name: "columnstore", collation: { locale: "simple" } }"#)))
        #expect(unknown.typeDescription == "columnstore")
        #expect(unknown.problems == [#"“$**” is indexed as "columnstore", which PuggleDB can’t edit."#])
        var changed = unknown
        changed.fields[0].kind = .wildcard
        #expect(changed.document["key"] == .document(["$**": .int32(1)]))
    }

    @Test("Generated names follow MongoDB's rule: path and value per field, joined by underscores")
    func generatedNames() {
        let cases: [([IndexDefinition.Field], String)] = [
            ([.init(path: "lastName"), .init(path: "firstName", kind: .descending)], "lastName_1_firstName_-1"),
            ([.init(path: "title", kind: .text), .init(path: "body", kind: .text)], "title_text_body_text"),
            ([.init(path: "loc", kind: .twoDSphere)], "loc_2dsphere"),
            ([.init(path: "loc", kind: .twoD)], "loc_2d"),
            ([.init(path: "h", kind: .hashed)], "h_hashed"),
            ([.init(path: "$**", kind: .wildcard)], "$**_1"),
            ([.init(path: "a.$**", kind: .wildcard)], "a.$**_1"),
            ([.init(path: "p.q"), .init(path: "r", kind: .descending)], "p.q_1_r_-1"),
            ([], ""),
        ]
        for (fields, name) in cases {
            #expect(IndexDefinition(fields: fields).generatedName == name)
            #expect(IndexDefinition(fields: fields).effectiveName == name)
            #expect(IndexDefinition(fields: fields, name: "mine").effectiveName == "mine")
        }
    }

    @Test("Type descriptions and properties use the Index Manager's short forms, a TTL in the largest unit that divides it")
    func descriptions() throws {
        #expect(IndexDefinition(fields: [.init(path: "a")]).typeDescription == "Single field")
        #expect(IndexDefinition(fields: [.init(path: "a"), .init(path: "b")]).typeDescription == "Compound")
        #expect(IndexDefinition(fields: [.init(path: "a"), .init(path: "t", kind: .text)]).typeDescription == "Text")
        #expect(IndexDefinition(fields: [.init(path: "g", kind: .twoDSphere), .init(path: "a")]).typeDescription == "2dsphere")
        #expect(IndexDefinition(fields: [.init(path: "g", kind: .twoD)]).typeDescription == "2d")
        #expect(IndexDefinition(fields: [.init(path: "h", kind: .hashed)]).typeDescription == "Hashed")
        #expect(IndexDefinition(fields: [.init(path: "$**", kind: .wildcard)]).typeDescription == "Wildcard")
        #expect(IndexDefinition(fields: [.init(path: "$**", kind: .descending)]).typeDescription == "Wildcard")

        let durations: [(Int, String)] = [
            (3_600, "TTL 1 hour"), (2_592_000, "TTL 30 days"), (90, "TTL 90 seconds"), (86_400, "TTL 1 day"), (120, "TTL 2 minutes"),
            (1, "TTL 1 second"), (0, "TTL 0 seconds"), (7_200, "TTL 2 hours"), (60, "TTL 1 minute"),
        ]
        for (seconds, text) in durations {
            var definition = IndexDefinition(fields: [.init(path: "at")])
            definition.expireAfterSeconds = seconds
            #expect(definition.properties == [text])
        }
        let everything = try Self.definition(#"""
            { v: 2, key: { u: 1 }, name: "u_1", unique: true, sparse: true, hidden: true, partialFilterExpression: { u: 1 }, expireAfterSeconds: 3600,
              collation: { locale: "fr", strength: 2 } }
            """#)
        #expect(everything.properties == ["unique", "sparse", "TTL 1 hour", "partial", "hidden", "collation fr"])
        #expect(IndexDefinition(fields: [.init(path: "a")]).properties.isEmpty)
    }

    @Test("Problems are the server's refusals, in sentences, before sending: each rule MongoDB 8.0 checks")
    func problems() {
        func problems(_ fields: [IndexDefinition.Field], name: String = "", _ configure: (inout IndexDefinition) -> Void = { _ in }) -> [String] {
            var definition = IndexDefinition(fields: fields, name: name)
            configure(&definition)
            return definition.problems
        }
        #expect(problems([.init(path: "a"), .init(path: "b", kind: .descending)]).isEmpty)
        #expect(problems([]) == ["Add at least one field."])
        #expect(problems([.init(path: "")]) == ["A field has no name."])
        #expect(problems([.init(path: "a..b")]) == ["“a..b” has an empty part between its dots."])
        #expect(problems([.init(path: "a.")]) == ["“a.” has an empty part between its dots."])
        #expect(problems([.init(path: "$a")]) == ["“$a”: names in an index’s field paths can’t start with $."])
        #expect(problems([.init(path: "a"), .init(path: "a", kind: .descending)]) == ["“a” is in the index twice."])
        #expect(problems([.init(path: "a"), .init(path: "b")]) { $0.expireAfterSeconds = 10 } == ["A TTL index has exactly one field."])
        #expect(problems([.init(path: "_id")]) { $0.expireAfterSeconds = 10 } == ["The _id field can’t have a TTL."])
        #expect(problems([.init(path: "$**", kind: .wildcard)]) { $0.expireAfterSeconds = 10 } == ["A wildcard index can’t have a TTL."])
        #expect(problems([.init(path: "at")]) { $0.expireAfterSeconds = -1 } == ["A TTL is 0 to 2,147,483,647 seconds."])
        #expect(problems([.init(path: "at", kind: .hashed)]) { $0.expireAfterSeconds = 10 }.isEmpty)
        #expect(problems([.init(path: "h", kind: .hashed)]) { $0.isUnique = true } == ["A hashed index can’t be unique."])
        #expect(problems([.init(path: "h", kind: .hashed), .init(path: "i", kind: .hashed)]) == ["Only one field can be hashed."])
        #expect(problems([.init(path: "h", kind: .hashed), .init(path: "i")]).isEmpty)
        #expect(problems([.init(path: "$**", kind: .wildcard)]) { $0.isUnique = true; $0.isSparse = true }
            == ["A wildcard index can’t be unique.", "A wildcard index can’t be sparse."])
        #expect(problems([.init(path: "a.$**", kind: .wildcard), .init(path: "b.$**", kind: .wildcard)]) == ["Only one field can be a wildcard."])
        #expect(problems([.init(path: "$**", kind: .wildcard), .init(path: "b")])
            == ["A wildcard index on every field ($**) with other fields needs a wildcard projection."])
        #expect(problems([.init(path: "$**", kind: .wildcard), .init(path: "b")]) { $0.wildcardProjection = ["a": .int32(1)] }.isEmpty)
        #expect(problems([.init(path: "$**", kind: .wildcard), .init(path: "b")]) { $0.wildcardProjection = ["b.c": .int32(1)] }
            == ["“b” is both a field of the index and in its wildcard projection."])
        #expect(problems([.init(path: "a.$**", kind: .wildcard)]) { $0.wildcardProjection = ["a": .int32(1)] }
            == ["A wildcard projection needs the wildcard field $**, which covers every field."])
        #expect(problems([.init(path: "a", kind: .wildcard)]) == ["A wildcard field’s path is $** or ends in .$** (“address.$**”)."])
        #expect(problems([.init(path: "a.$**", kind: .hashed)]) == ["“a.$**” can only be a wildcard field."])
        #expect(problems([.init(path: "$**", kind: .text)]).isEmpty)
        #expect(problems([.init(path: "t", kind: .text), .init(path: "a"), .init(path: "u", kind: .text)])
            == ["A text index’s text fields must be next to each other."])
        #expect(problems([.init(path: "a"), .init(path: "t", kind: .text), .init(path: "u", kind: .text), .init(path: "b", kind: .descending)]).isEmpty)
        #expect(problems([.init(path: "t", kind: .text), .init(path: "g", kind: .twoDSphere)]) == ["An index can’t mix text and 2dsphere fields."])
        #expect(problems([.init(path: "a.$**", kind: .wildcard), .init(path: "h", kind: .hashed), .init(path: "g", kind: .twoD)])
            == ["An index can’t mix 2d, hashed and wildcard fields.", "A 2d field must be the index’s first field."])
        #expect(problems([.init(path: "a"), .init(path: "g", kind: .twoD)]) == ["A 2d field must be the index’s first field."])
        #expect(problems([.init(path: "g", kind: .twoD), .init(path: "h", kind: .twoD)]) == ["Only one field can be 2d."])
        #expect(problems([.init(path: "g", kind: .twoD), .init(path: "a")]).isEmpty)
        #expect(problems([.init(path: "g", kind: .twoD)]) { $0.min = 10; $0.max = 10 } == ["A 2d index’s minimum must be less than its maximum."])
        #expect(problems([.init(path: "g", kind: .twoD)]) { $0.min = 200 } == ["A 2d index’s minimum must be less than its maximum."])
        #expect(problems([.init(path: "g", kind: .twoD)]) { $0.bits = 33 } == ["A 2d index’s precision is 1 to 32 bits."])
        #expect(problems([.init(path: "g", kind: .twoD)]) { $0.collation = ["locale": .string("fr")] } == ["A 2d index can’t have a collation."])
        #expect(problems([.init(path: "t", kind: .text)]) { $0.collation = ["locale": .string("fr")] } == ["A text index can’t have a collation."])
        #expect(problems([.init(path: "g", kind: .twoDSphere), .init(path: "h", kind: .twoDSphere)]).isEmpty)
        #expect(problems([.init(path: "a")]) { $0.isSparse = true; $0.partialFilterExpression = ["a": .int32(1)] }
            == ["An index can’t be both partial and sparse."])
        #expect(problems([.init(path: "_id")]) { $0.isHidden = true; $0.isUnique = true; $0.isSparse = true } == [
            "An index on _id alone can’t be hidden.", "An index on _id alone can’t be marked unique: _id is unique already.",
            "An index on _id alone can’t be sparse.",
        ])
        #expect(problems([.init(path: "_id", kind: .hashed)]) { $0.isHidden = true }.isEmpty)
        #expect(problems([.init(path: "a")], name: "_id_") == ["The name _id_ belongs to the _id index."])
        #expect(problems([.init(path: "_id")], name: "_id_").isEmpty)
    }

    @Test("A change is none, hidden, a TTL's seconds, or a rebuild: catches an edit of fields done with collMod")
    func changes() throws {
        let base = try Self.definition(#"{ v: 2, key: { at: 1 }, name: "at_1", expireAfterSeconds: 60 }"#)
        #expect(IndexDefinition.change(from: base, to: base) == .none)
        var named = base
        named.name = "at_1"
        #expect(IndexDefinition.change(from: base, to: named) == .none)
        var hidden = base
        hidden.isHidden = true
        #expect(IndexDefinition.change(from: base, to: hidden) == .hidden(true))
        #expect(IndexDefinition.change(from: hidden, to: base) == .hidden(false))
        var longer = base
        longer.expireAfterSeconds = 120
        #expect(IndexDefinition.change(from: base, to: longer) == .expireAfterSeconds(120))
        var both = longer
        both.isHidden = true
        #expect(IndexDefinition.change(from: base, to: both) == .rebuild)
        var noTTL = base
        noTTL.expireAfterSeconds = nil
        #expect(IndexDefinition.change(from: base, to: noTTL) == .rebuild)
        #expect(IndexDefinition.change(from: noTTL, to: base) == .rebuild)
        var renamed = base
        renamed.name = "when"
        #expect(IndexDefinition.change(from: base, to: renamed) == .rebuild)
        var refielded = base
        refielded.fields.append(.init(path: "b"))
        #expect(IndexDefinition.change(from: base, to: refielded) == .rebuild)
        var unique = base
        unique.isUnique = true
        #expect(IndexDefinition.change(from: base, to: unique) == .rebuild)
        // Weights of fields no longer indexed don't count: the index sent is the same.
        let text = try Self.definition(#"{ v: 2, key: { _fts: "text", _ftsx: 1 }, name: "t", weights: { t: 1 } }"#)
        var stale = text
        stale.weights = ["t": .int32(1), "gone": .int32(5)]
        #expect(IndexDefinition.change(from: text, to: stale) == .none)
    }
}
