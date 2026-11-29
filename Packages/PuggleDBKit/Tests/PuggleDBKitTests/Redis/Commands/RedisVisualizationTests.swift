import Foundation
import Testing
@testable import PuggleDBKit

/// Which views a result card offers for a command, and the one it opens in.
@Suite("Redis visualizations", .timeLimit(.minutes(1)))
struct RedisVisualizationTests {
    private func choice(_ line: String, reply: RedisValue? = nil, mode: RedisWorkbenchResultsMode = .separate) -> RedisVisualizationChoice {
        RedisVisualization.choice(for: RedisCommand(arguments: (try? RedisCommandLine.split(line)) ?? []), reply: reply, resultsMode: mode)
    }

    @Test("Each command gets its views, Text first, opening in its default", arguments: [
        ("FT.SEARCH idx *", [RedisVisualization.text, .searchResults], RedisVisualization.searchResults),
        ("ft.aggregate idx * GROUPBY 1 @city", [.text, .searchResults], .searchResults),
        ("FT.INFO idx", [.text, .indexInfo], .indexInfo),
        ("FT.EXPLAIN idx @name:pug", [.text, .planTree], .planTree),
        ("FT.EXPLAINCLI idx @name:pug", [.text, .planTree], .planTree),
        ("FT.PROFILE idx SEARCH QUERY *", [.text, .planTree, .searchResults], .planTree),
        ("JSON.GET doc $", [.text, .json], .json),
        ("JSON.MGET a b $", [.text, .json], .json),
        ("TS.RANGE temp - +", [.text, .chart], .chart),
        ("TS.MREVRANGE - + FILTER area=1", [.text, .chart], .chart),
        ("CLIENT LIST", [.text, .clients], .clients),
        ("client list type normal", [.text, .clients], .clients),
        ("GEOSEARCH places FROMLONLAT 1 2 BYRADIUS 5 km WITHCOORD", [.text, .geoPoints], .geoPoints),
        ("GEORADIUS_RO places 1 2 5 km withcoord withdist", [.text, .geoPoints], .geoPoints),
        ("GEOPOS places a b", [.text, .geoPoints], .geoPoints),
        ("GEOSEARCH places FROMLONLAT 1 2 BYRADIUS 5 km", [.text], .text),
        ("FT.SEARCH idx \"@place:[2.35 48.85 10 km]\"", [.text, .searchResults, .geoPoints], .searchResults),
        ("FT.AGGREGATE idx * GEOFILTER place 1 2 3 km", [.text, .searchResults, .geoPoints], .searchResults),
        ("FT.HYBRID idx \"@shape:[WITHIN $poly]\"", [.text, .searchResults, .geoPoints], .searchResults),
        ("TS.GET temp", [.text], .text),
        ("FT.TAGVALS idx tags", [.text], .text),
        ("CLIENT INFO", [.text], .text),
        ("SET a b", [.text], .text),
    ])
    func views(_ line: String, _ views: [RedisVisualization], _ defaultView: RedisVisualization) {
        let found = choice(line)
        #expect(found.views == views)
        #expect(found.defaultView == defaultView)
    }

    @Test("FT.HYBRID and FT.CURSOR READ open as a table, as their replies are read as rows: catches a hybrid search or a cursor's next rows offered as text alone")
    func hybridAndCursorTables() {
        let hybrid = choice("FT.HYBRID idx SEARCH \"@name:pug\" VSIM @embedding $vector PARAMS 2 vector abcd")
        #expect(hybrid.views == [.text, .searchResults])
        #expect(hybrid.defaultView == .searchResults)
        let reply = RedisValue.array([.bulk("total_results"), .integer(1), .bulk("results"), .array([.array([.bulk("__key"), .bulk("pug:1")])]),
                                      .bulk("warnings"), .array([]), .bulk("execution_time"), .bulk("0.5")])
        #expect(choice("FT.HYBRID idx SEARCH * VSIM @v $q PARAMS 2 q abcd", reply: reply).defaultView == .searchResults)
        let hybridCommand = RedisCommand(arguments: (try? RedisCommandLine.split("FT.HYBRID idx SEARCH * VSIM @v $q PARAMS 2 q abcd")) ?? [])
        if case .hybrid(let result)? = RedisSearch.interpret(reply, for: hybridCommand) {
            #expect(result.total == 1)
        } else {
            Issue.record("The hybrid reply isn’t read as rows, so its table would be empty.")
        }
        let cursor = choice("FT.CURSOR READ idx 42 COUNT 100")
        #expect(cursor.views == [.text, .searchResults])
        #expect(cursor.defaultView == .searchResults)
        #expect(choice("FT.CURSOR DEL idx 42").views == [.text])
    }

    @Test("Command patterns match whole words only: catches TS.RANGEX or GETDEL picking up a view")
    func wholeWords() {
        #expect(choice("TS.RANGEX a").views == [.text])
        #expect(choice("GETDEL a", reply: .bulk("{\"a\":1}")).views == [.text])
        #expect(RedisVisualizationRule.matches(pattern: "FT.*", text: "FT.SEARCH idx"))
        #expect(!RedisVisualizationRule.matches(pattern: "FT.*", text: "FTXSEARCH idx"))
        #expect(RedisVisualizationRule.matches(pattern: "CLIENT LIST", text: "CLIENT LIST"))
    }

    @Test("GET offers JSON only when its value is a JSON object or array: catches a plain string offered as JSON")
    func getJSON() {
        let json = choice("GET doc", reply: .bulk(" {\"name\": \"pug\", \"age\": 3}"))
        #expect(json.views == [.text, .json])
        #expect(json.defaultView == .text)
        #expect(choice("GET doc", reply: .bulk("[1, 2]")).views == [.text, .json])
        #expect(choice("GET doc", reply: .bulk("plain")).views == [.text])
        #expect(choice("GET doc", reply: .bulk("{broken")).views == [.text])
        #expect(choice("GET doc", reply: .null).views == [.text])
        #expect(choice("GET doc").views == [.text])
    }

    @Test("Errors and group or silent cards show text alone: catches a table drawn from an error reply")
    func textOnly() {
        #expect(choice("FT.SEARCH idx *", reply: .error(RedisError(message: "Unknown index name"))) == .textOnly)
        #expect(choice("FT.SEARCH idx *", mode: .group) == .textOnly)
        #expect(choice("CLIENT LIST", mode: .silent) == .textOnly)
        #expect(choice("") == .textOnly)
    }

    @Test("Search queries are read only up to PARAMS, so a vector blob isn’t scanned and a geo-looking param doesn’t count: catches blobs searched for filters")
    func paramsCut() {
        #expect(RedisVisualization.queryText(["FT.SEARCH", "idx", "*=>[KNN 3 @v $blob]", "PARAMS", "2", "blob", "@p:[1 2 3 km]"])
                == "FT.SEARCH idx *=>[KNN 3 @v $blob]")
        #expect(choice("FT.SEARCH idx * PARAMS 2 q \"@p:[1 2 3 km]\"").views == [.text, .searchResults])
        // PARAMS as the query itself isn’t a cut.
        #expect(RedisVisualization.queryText(["FT.SEARCH", "idx", "PARAMS", "x"]) == "FT.SEARCH idx PARAMS x")
        let long = String(repeating: "a", count: 30_000)
        #expect(RedisVisualization.queryText(["GEOSEARCH", long]).count == RedisVisualization.queryTextLimit)
    }

    @Test("A broken pattern never matches instead of failing")
    func brokenPattern() {
        #expect(!RedisVisualizationRule.search("([", in: "anything"))
    }
}
