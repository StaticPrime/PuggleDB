import Foundation
import Testing
@testable import PuggleDBKit

/// `FT.EXPLAIN`, `FT.EXPLAINCLI` and `FT.PROFILE` read into trees, from what Redis 8.12, search 2.10 and a Redis 8.12
/// cluster sent.
@Suite("Redis search plans and profiles", .timeLimit(.minutes(1)))
struct RedisSearchPlanTests {
    // MARK: Plans

    @Test("A plan reads into a tree of operators and leaves, the same from FT.EXPLAIN and FT.EXPLAINCLI: catches nested braces mismatched",
          arguments: RedisSearchFixtures.protocols)
    func complexPlan(_ protocolVersion: Int) throws {
        let explain = try #require(RedisSearchPlan.parse(try RedisSearchFixtures.reply("explain-complex", protocolVersion)))
        let cli = try #require(RedisSearchPlan.parse(try RedisSearchFixtures.reply("explaincli-complex", protocolVersion)))
        #expect(explain == cli)
        #expect(explain.kind == .intersect)
        let kinds = explain.children.map(\.kind)
        #expect(kinds.contains(.tag) && kinds.contains(.numeric) && kinds.contains(.not) && kinds.contains(.optional))
        #expect(kinds.contains(.union) && kinds.contains(.wildcard) && kinds.contains(.geo) && kinds.contains(.suffix) && kinds.contains(.infix))
        let tag = try #require(explain.children.first { $0.kind == .tag })
        #expect(tag.field == "breed")
        #expect(tag.children.map(\.kind) == [.term, .prefix])
        #expect(tag.children.first?.detail == "border collie")
        let numeric = try #require(explain.children.first { $0.kind == .numeric })
        #expect(numeric.field == "age")
        #expect(numeric.detail == "1.000000 <= @age < 5.000000")
        let geo = try #require(explain.children.first { $0.kind == .geo })
        #expect(geo.field == "location")
        let optional = try #require(explain.children.first { $0.kind == .optional })
        #expect(optional.children.first?.kind == .union)
        #expect(optional.children.first?.field == "name")
        #expect(optional.children.first?.children.map(\.kind) == [.term, .expandedTerm])
        #expect(Set(explain.allNodes.map(\.id)).count == explain.allNodes.count)
    }

    @Test("Vector searches, ranges, wildcards, shapes, missing values and weights read their parts: catches a KNN plan’s summary lost")
    func otherPlans() throws {
        let knn = try #require(RedisSearchPlan.parse(try RedisSearchFixtures.reply("explain-knn", 2)))
        #expect(knn.kind == .vector)
        #expect(knn.children.first?.kind == .numeric)
        #expect(knn.attributes?.contains("K=3 nearest vectors") == true)
        let range = try #require(RedisSearchPlan.parse(try RedisSearchFixtures.reply("explain-range", 2)))
        #expect(range.allNodes.contains { $0.kind == .vector && $0.detail?.contains("0.2 distance radius") == true })
        #expect(RedisSearchPlan.parse(try RedisSearchFixtures.reply("explain-wildcard", 2))?.kind == .all)
        let shapes = try #require(RedisSearchPlan.parse(try RedisSearchFixtures.reply("explain-shapes", 3)))
        #expect(shapes.children.map(\.kind).starts(with: [.geoShape, .missing]))
        #expect(shapes.children.contains { $0.kind == .missing && $0.field == "n" })
        let weights = try #require(RedisSearchPlan.parse(try RedisSearchFixtures.reply("explain-weight", 2)))
        #expect(weights.children.first?.kind == .union)
        #expect(weights.children.first?.attributes?.contains("$weight: 3") == true)
        #expect(weights.allNodes.contains { $0.kind == .term && $0.attributes?.contains("$weight: 2") == true })
    }

    // MARK: Profiles

    @Test("A Redis 8 profile reads its results, iterator tree, result processors and timings: catches the Shards wrapper not unwrapped",
          arguments: RedisSearchFixtures.protocols)
    func redis8Profile(_ protocolVersion: Int) throws {
        let profile = try RedisSearchProfile(reply: RedisSearchFixtures.reply("profile-search", protocolVersion),
                                             command: RedisSearchFixtures.command("profile-search"))
        guard case .search(let results) = profile.results else { Issue.record("Expected search results"); return }
        #expect(results.documents.map(\.key) == [RedisKey("dog:2")])
        #expect(profile.shards.count == 1)
        #expect(profile.coordinator == nil)
        let shard = profile.shards[0]
        #expect((shard.totalTime ?? 0) > 0)
        #expect(shard.warnings.isEmpty)
        let iterators = try #require(shard.iterators)
        #expect(iterators.type == "INTERSECT")
        #expect(iterators.children.map(\.type) == ["UNION", "TAG"])
        #expect(iterators.children[0].children.map(\.term) == ["nap", "+nap"])
        #expect(iterators.children[1].size == 6)
        #expect(iterators.counterName == "Number of reading operations")
        #expect(shard.resultProcessors.map(\.type) == ["Index", "Scorer", "Sorter", "Threadsafe-Loader"])
        #expect(shard.resultProcessors.last?.details.contains { $0.name == "GIL-Time" } == true)
        #expect(shard.statistics.contains { $0.name == "Workers queue time" })
    }

    @Test("A profile from before Redis 8 reads to the same tree, children written one after another: catches inline children read as keys",
          arguments: RedisSearchFixtures.protocols)
    func olderProfile(_ protocolVersion: Int) throws {
        let profile = try RedisSearchProfile(reply: RedisSearchFixtures.reply("profile-search-v2", protocolVersion),
                                             command: RedisSearchFixtures.command("profile-search-v2"))
        guard case .search(let results) = profile.results else { Issue.record("Expected search results"); return }
        #expect(results.total == 1)
        let shard = try #require(profile.shards.first)
        #expect(shard.warnings.isEmpty)
        let iterators = try #require(shard.iterators)
        #expect(iterators.type == "INTERSECT")
        #expect(iterators.children.map(\.type) == ["UNION", "TAG"])
        #expect(iterators.children[0].children.map(\.term) == ["nap", "+nap"])
        #expect(iterators.counterName == "Counter")
        #expect(shard.resultProcessors.map(\.type) == ["Index", "Scorer", "Sorter", "Loader"])
        let knn = try RedisSearchProfile(reply: RedisSearchFixtures.reply("profile-knn-v2", protocolVersion),
                                         command: RedisSearchFixtures.command("profile-knn-v2"))
        let vector = try #require(knn.shards.first?.iterators)
        #expect(vector.type == "VECTOR")
        #expect(vector.children.map(\.type) == ["TAG"])
    }

    @Test("Aggregation profiles read their rows and field loads in every format", arguments: RedisSearchFixtures.protocols)
    func aggregateProfiles(_ protocolVersion: Int) throws {
        for name in ["profile-aggregate", "profile-aggregate-v2"] {
            let profile = try RedisSearchProfile(reply: RedisSearchFixtures.reply(name, protocolVersion), command: RedisSearchFixtures.command(name))
            guard case .aggregate(let result) = profile.results else { Issue.record("Expected rows in \(name)"); continue }
            #expect(result.rows.count == 3)
            #expect(profile.shards.first?.iterators?.type == "WILDCARD")
            #expect(profile.shards.first?.resultProcessors.last?.type == "Grouper")
        }
        let modern = try RedisSearchProfile(reply: RedisSearchFixtures.reply("profile-aggregate", protocolVersion))
        let loader = try #require(modern.shards.first?.resultProcessors.first { $0.type == "Threadsafe-Loader" })
        #expect(loader.fieldLoads.map(\.term) == ["size"])
        guard case .aggregate = modern.results else { Issue.record("Rows should be recognized without the command"); return }
    }

    @Test("Hybrid profiles read their parts and the coordinator: catches the profile after the hybrid pairs taken for a result",
          arguments: RedisSearchFixtures.protocols)
    func hybridProfile(_ protocolVersion: Int) throws {
        let profile = try RedisSearchProfile(reply: RedisSearchFixtures.reply("profile-hybrid", protocolVersion),
                                             command: RedisSearchFixtures.command("profile-hybrid"))
        guard case .hybrid(let result) = profile.results else { Issue.record("Expected hybrid rows"); return }
        #expect(result.total == 12)
        let shard = try #require(profile.shards.first)
        #expect(shard.parts.map(\.name) == ["SEARCH", "VSIM"])
        #expect(shard.parts[1].iterators?.type == "VECTOR")
        #expect(profile.coordinator?.resultProcessors.first?.type == "Hybrid Merger")
        let guessed = try RedisSearchProfile(reply: RedisSearchFixtures.reply("profile-hybrid", protocolVersion))
        guard case .hybrid = guessed.results else { Issue.record("Hybrid rows should be recognized without the command"); return }
    }

    @Test("A cluster’s profile has one entry per shard, each with its ID: catches only the first shard read", arguments: RedisSearchFixtures.protocols)
    func clusterProfile(_ protocolVersion: Int) throws {
        let profile = try RedisSearchProfile(reply: RedisSearchFixtures.reply("cluster-profile-search", protocolVersion),
                                             command: RedisSearchFixtures.command("cluster-profile-search"))
        #expect(profile.shards.count == 3)
        #expect(Set(profile.shards.compactMap(\.name)).count == 3)
        #expect(profile.shards.allSatisfy { $0.iterators?.type == "INTERSECT" })
        #expect(profile.shards.allSatisfy { $0.statistics.contains { $0.name == "Coordinator dispatch time [ms]" } })
        guard case .search(let results) = profile.results else { Issue.record("Expected search results"); return }
        #expect(results.total == 16)
        let aggregate = try RedisSearchProfile(reply: RedisSearchFixtures.reply("cluster-profile-aggregate", protocolVersion),
                                               command: RedisSearchFixtures.command("cluster-profile-aggregate"))
        #expect(aggregate.shards.count == 3)
        #expect(aggregate.shards.allSatisfy { $0.statistics.contains { $0.name == "Internal cursor reads" } })
    }
}

/// Search errors read with advice, from what the servers sent.
@Suite("Redis search errors", .timeLimit(.minutes(1)))
struct RedisSearchErrorTests {
    private func error(_ name: String, _ protocolVersion: Int = 2) throws -> RedisSearchError {
        let reply = try RedisSearchFixtures.reply(name, protocolVersion)
        let serverError = try #require(reply.error, "\(name) isn’t an error")
        return RedisSearchError(serverError, command: try RedisSearchFixtures.command(name))
    }

    @Test("Each common error is recognized with advice, in Redis 8’s coded form and the older plain form: catches advice only for one form",
          arguments: ["", "-v2"])
    func kinds(_ suffix: String) throws {
        #expect(try error("error-unknown-index" + suffix).kind == .unknownIndex)
        #expect(try error("error-unknown-index" + suffix).advice?.contains("“nope”") == true)
        let syntax = try error("error-syntax" + suffix)
        #expect(syntax.kind == .syntax)
        #expect(syntax.offset == 11)
        #expect(syntax.near == "b")
        #expect(syntax.advice?.contains("character 12") == true)
        #expect(try error("error-vector-size" + suffix).kind == .vectorSize)
        #expect(try error("error-not-loaded" + suffix).kind == .propertyNotLoaded)
        #expect(try error("error-not-loaded" + suffix).advice?.contains("@nickname") == true)
        #expect(try error("error-index-exists" + suffix).kind == .indexExists)
        #expect(try error("error-limit" + suffix).kind == .limitTooHigh)
        #expect(try error("error-other-database" + suffix).kind == .otherDatabase)
        #expect(try error("error-unknown-argument" + suffix).kind == .unknownArgument)
        #expect(try error("error-unknown-argument" + suffix).advice?.contains("“SORTBYE”") == true)
        #expect(try error("error-param-missing" + suffix).kind == .missingParameter)
        #expect(try error("cursor-read-gone" + suffix).kind == .cursorNotFound)
    }

    @Test("Redis 8’s INDEXMISSING and INDEXEMPTY refusals say how to fix the index, and the code is kept out of the text")
    func modernOnly() throws {
        let missing = try error("error-ismissing")
        #expect(missing.kind == .needsIndexMissing)
        #expect(!missing.serverText.hasPrefix("SEARCH_"))
        #expect(try error("error-empty").kind == .needsIndexEmpty)
        #expect(try error("error-limit").advice?.contains("1,000,000") == true)
        #expect(try error("error-syntax").errorDescription?.hasPrefix("Syntax error at offset 11 near b.") == true)
    }

    @Test("Errors that aren’t search’s own still read, and other errors pass through unchanged")
    func others() {
        #expect(RedisSearchError(RedisError(message: "ERR unknown command 'FT.SEARCH', with args beginning with: ")).kind == .searchUnavailable)
        #expect(RedisSearchError(RedisError(message: "NOPERM this user has no permissions to run the 'ft.search' command")).kind == .notPermitted)
        #expect(RedisSearchError(RedisError(message: "ERR something new")).advice == nil)
        let connection = DatabaseError.connection(message: "gone")
        #expect(RedisSearchError.wrapping(connection) as? DatabaseError == connection)
    }
}

/// GEO replies read into points for a plot.
@Suite("Redis GEO points", .timeLimit(.minutes(1)))
struct RedisGeoTests {
    @Test("GEOSEARCH with every WITH option reads distance, hash and coordinates in order: catches the hash read as a coordinate",
          arguments: RedisSearchFixtures.protocols)
    func everything(_ protocolVersion: Int) throws {
        let points = try #require(RedisGeo.points(for: RedisSearchFixtures.command("geo-search-all"),
                                                   reply: RedisSearchFixtures.reply("geo-search-all", protocolVersion)))
        #expect(points.map(\.memberText) == ["Puddle Lane Rescue", "Snoozy Hollow", "Wagtail Commons", "Biscuit Hill Shelter"])
        let first = points[0]
        #expect(first.distance == 6.4928)
        #expect(first.hash == 1558068121280345)
        #expect(abs((first.longitude ?? 0) + 122.6765) < 0.0001)
        #expect(abs((first.latitude ?? 0) - 45.5231) < 0.0001)
        // Redis’s own distance agrees with the haversine used here.
        let distance = RedisGeo.distance(fromLongitude: -122.6, latitude: 45.5, toLongitude: first.longitude ?? 0, latitude: first.latitude ?? 0)
        #expect(abs(distance / 1000 - 6.4928) < 0.001)
    }

    @Test("Each GEO reply form reads into points", arguments: RedisSearchFixtures.protocols)
    func forms(_ protocolVersion: Int) throws {
        func points(_ name: String) throws -> [RedisGeoPoint] {
            try #require(RedisGeo.points(for: RedisSearchFixtures.command(name), reply: RedisSearchFixtures.reply(name, protocolVersion)))
        }
        #expect(try points("geo-search-coord").allSatisfy { $0.hasCoordinates && $0.distance == nil })
        #expect(try points("geo-search-plain").allSatisfy { !$0.hasCoordinates })
        #expect(try points("geo-search-plain").count == 4)
        #expect(try points("geo-search-box").count == 3)
        #expect(try points("geo-radius").allSatisfy { $0.hasCoordinates && $0.distance != nil && $0.hash == nil })
        #expect(try points("geo-radiusbymember").first { $0.memberText == "Puddle Lane Rescue" }?.distance == 0)
        let positions = try points("geo-pos")
        #expect(positions.map(\.memberText) == ["Puddle Lane Rescue", "nowhere", "Snoozy Hollow"])
        #expect(positions.map(\.hasCoordinates) == [true, false, true])
        #expect(RedisGeo.points(for: RedisCommand("GET", "x"), reply: .bulk("y")) == nil)
    }

    @Test("A search’s area and the points’ bounds come from the command and the points")
    func areasAndBounds() throws {
        let box = try #require(RedisGeo.searchArea(of: try RedisSearchFixtures.command("geo-search-box")))
        #expect(box.member == Data("Puddle Lane Rescue".utf8))
        #expect(box.width == 400 && box.height == 500 && box.unit == .kilometers)
        let radius = try #require(RedisGeo.searchArea(of: try RedisSearchFixtures.command("geo-radius")))
        #expect(radius.longitude == -122.6 && radius.latitude == 45.5 && radius.radius == 300)
        let byMember = try #require(RedisGeo.searchArea(of: try RedisSearchFixtures.command("geo-radiusbymember")))
        #expect(byMember.unit == .miles && byMember.radius == 250)
        let points = [RedisGeoPoint(member: Data("a".utf8), longitude: -122, latitude: 45), RedisGeoPoint(member: Data("b".utf8), longitude: -121, latitude: 47),
                      RedisGeoPoint(member: Data("c".utf8))]
        let bounds = try #require(RedisGeo.bounds(of: points))
        #expect(bounds == RedisGeoBounds(minLongitude: -122, maxLongitude: -121, minLatitude: 45, maxLatitude: 47))
        #expect(bounds.padded(by: 0.1).minLongitude < -122)
        #expect(RedisGeo.bounds(of: [RedisGeoPoint(member: Data())]) == nil)
        #expect(RedisGeoUnit.miles.meters == 1609.344)
    }

    @Test("A search’s GEO field reads into points labeled by key: catches values out of range plotted")
    func searchPoints() throws {
        let result = try RedisSearchResult(reply: RedisSearchFixtures.reply("search-geo", 2), command: RedisSearchFixtures.command("search-geo"))
        let points = RedisGeo.points(in: result, field: "location")
        #expect(points.count == result.documents.count)
        #expect(points.allSatisfy { $0.hasCoordinates && String(decoding: $0.member, as: UTF8.self).hasPrefix("dog:") })
        #expect(RedisGeo.coordinates("200,10") == nil)
        #expect(RedisGeo.coordinates("-122.5, 45.25")?.latitude == 45.25)
    }
}
