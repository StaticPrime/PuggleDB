import Foundation

// MARK: Visualizations

/// A way to show a command’s result besides text. The views themselves are drawn by the app from other layers’
/// parsers; this decides which apply to a command and which one a result card opens in.
public enum RedisVisualization: String, Hashable, Sendable, Codable, CaseIterable {
    /// The reply as text, always available.
    case text
    /// `FT.SEARCH`, `FT.AGGREGATE`, `FT.HYBRID` and `FT.CURSOR READ` results (and `FT.PROFILE`’s result part) as a table:
    /// every reply `RedisSearch.interpret` reads as rows.
    case searchResults
    /// `FT.INFO` as a table of the index’s attributes.
    case indexInfo
    /// `FT.EXPLAIN`’s and `FT.EXPLAINCLI`’s query plan, or `FT.PROFILE`’s profile, as a tree.
    case planTree
    /// `JSON.GET` and `JSON.MGET` replies, or a `GET` value that is JSON, as a JSON tree.
    case json
    /// `TS.RANGE`, `TS.REVRANGE`, `TS.MRANGE` and `TS.MREVRANGE` samples as a chart.
    case chart
    /// `CLIENT LIST` as a table, a row per connection.
    case clients
    /// Places with coordinates as points: GEO searches with `WITHCOORD`, `GEOPOS`, and Search queries with a geo filter.
    case geoPoints

    public var displayName: String {
        switch self {
        case .text: "Text"
        case .searchResults: "Table"
        case .indexInfo: "Index"
        case .planTree: "Plan"
        case .json: "JSON"
        case .chart: "Chart"
        case .clients: "Clients"
        case .geoPoints: "Places"
        }
    }
}

/// The views that apply to a result, in order (Text first), and the one it opens in.
public struct RedisVisualizationChoice: Hashable, Sendable {
    public var views: [RedisVisualization]
    public var defaultView: RedisVisualization

    public init(views: [RedisVisualization], defaultView: RedisVisualization) {
        self.views = views
        self.defaultView = defaultView
    }

    /// Text alone.
    public static let textOnly = RedisVisualizationChoice(views: [.text], defaultView: .text)
}

extension RedisVisualization {
    /// The most of a command’s text the query patterns read.
    static let queryTextLimit = 20_000

    /// The views for a command and its reply (nil before it has one). Text always applies; an error reply, or a
    /// group or silent card, shows text alone. A rule matches the command’s start (`FT.*` style, `*` standing for any
    /// word), and some also look at the rest of the command (WITHCOORD, a geo filter) or at the reply (a `GET`
    /// value that is JSON). The first matching rule marked default picks the view the card opens in.
    public static func choice(for command: RedisCommand, reply: RedisValue? = nil,
                              resultsMode: RedisWorkbenchResultsMode = .separate) -> RedisVisualizationChoice {
        guard resultsMode == .separate, reply?.error == nil, !command.arguments.isEmpty else { return .textOnly }
        let words = command.arguments.map { String(decoding: $0, as: UTF8.self) }
        let text = String(words.joined(separator: " ").prefix(queryTextLimit))
        let query = queryText(words)
        var views: [RedisVisualization] = [.text]
        var defaultView: RedisVisualization?
        for rule in RedisVisualizationRule.all where rule.matches(command: text, query: query, reply: reply) {
            if !views.contains(rule.view) { views.append(rule.view) }
            if rule.isDefault, defaultView == nil { defaultView = rule.view }
        }
        return RedisVisualizationChoice(views: views, defaultView: defaultView ?? .text)
    }

    /// The command text the query patterns read: at most 20,000 characters, and for Search commands only what comes
    /// before a `PARAMS` argument (from the fourth word on), so vector blobs aren’t scanned.
    static func queryText(_ words: [String]) -> String {
        var kept = words
        if words.first?.uppercased().hasPrefix("FT.") == true,
           let params = words.indices.first(where: { $0 >= 3 && words[$0].caseInsensitiveCompare("PARAMS") == .orderedSame }) {
            kept = Array(words[..<params])
        }
        return String(kept.joined(separator: " ").prefix(queryTextLimit))
    }
}

/// When a view applies: command patterns, optional patterns over the query that must (or mustn’t) match, an optional
/// look at the reply, and whether it’s the view to open in.
struct RedisVisualizationRule: Sendable {
    var view: RedisVisualization
    /// Matched case-insensitively against the start of the command, whole words only; `*` stands for any word part.
    var commands: [String]
    /// At least one must match the query text, when there are any.
    var anyPatterns: [String] = []
    /// None may match the query text.
    var nonePatterns: [String] = []
    var isDefault: Bool
    /// The reply must pass this, when there is a reply.
    var replyCheck: (@Sendable (RedisValue) -> Bool)?

    func matches(command text: String, query: String, reply: RedisValue?) -> Bool {
        guard commands.contains(where: { Self.matches(pattern: $0, text: text) }) else { return false }
        if !anyPatterns.isEmpty, !anyPatterns.contains(where: { Self.search($0, in: query) }) { return false }
        if nonePatterns.contains(where: { Self.search($0, in: query) }) { return false }
        if let replyCheck {
            guard let reply, replyCheck(reply) else { return false }
        }
        return true
    }

    /// Whether a command pattern (`FT.SEARCH`, `TS.*`, `CLIENT LIST`) matches the start of the text.
    static func matches(pattern: String, text: String) -> Bool {
        let escaped = pattern.split(separator: "*", omittingEmptySubsequences: false).map { NSRegularExpression.escapedPattern(for: String($0)) }
        return search("^" + escaped.joined(separator: "\\S*") + "(\\s|$)", in: text)
    }

    /// Whether a regular expression matches somewhere in the text, ignoring case; an invalid one never does.
    static func search(_ pattern: String, in text: String) -> Bool {
        guard let expression = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return false }
        return expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    /// Whether a reply is a string holding a JSON object or array.
    static func holdsJSON(_ reply: RedisValue) -> Bool {
        guard let data = reply.data else { return false }
        let trimmed = data.drop { $0 == 0x20 || $0 == 0x09 || $0 == 0x0A || $0 == 0x0D }
        guard let first = trimmed.first, first == 0x7B || first == 0x5B else { return false }
        return (try? JSONSerialization.jsonObject(with: Data(trimmed))) != nil
    }

    static let geoSearches = ["GEOSEARCH", "GEORADIUS", "GEORADIUS_RO", "GEORADIUSBYMEMBER", "GEORADIUSBYMEMBER_RO"]
    /// A radius filter in a Search query (`@place:[lon lat radius km]`) or `GEOFILTER`, or a shape filter.
    static let searchGeoPatterns = [
        #"@[\w.$-]+:\[\s*\S+\s+\S+\s+\S+\s+(m|km|mi|ft)\s*\]"#,
        #"(^|\s)GEOFILTER(\s|$)"#,
        #"@[\w.$-]+:\[\s*(WITHIN|CONTAINS|INTERSECTS|DISJOINT)\s"#,
    ]

    /// Every rule, in order.
    static let all: [RedisVisualizationRule] = [
        RedisVisualizationRule(view: .searchResults, commands: ["FT.SEARCH", "FT.AGGREGATE", "FT.HYBRID", "FT.CURSOR READ"], isDefault: true),
        RedisVisualizationRule(view: .indexInfo, commands: ["FT.INFO"], isDefault: true),
        RedisVisualizationRule(view: .planTree, commands: ["FT.EXPLAIN", "FT.EXPLAINCLI", "FT.PROFILE"], isDefault: true),
        RedisVisualizationRule(view: .searchResults, commands: ["FT.PROFILE"], isDefault: false),
        RedisVisualizationRule(view: .json, commands: ["JSON.GET", "JSON.MGET"], isDefault: true),
        RedisVisualizationRule(view: .json, commands: ["GET"], isDefault: false, replyCheck: holdsJSON),
        RedisVisualizationRule(view: .chart, commands: ["TS.RANGE", "TS.REVRANGE", "TS.MRANGE", "TS.MREVRANGE"], isDefault: true),
        RedisVisualizationRule(view: .clients, commands: ["CLIENT LIST"], isDefault: true),
        RedisVisualizationRule(view: .geoPoints, commands: geoSearches, anyPatterns: [#"(^|\s)WITHCOORD(\s|$)"#], isDefault: true),
        RedisVisualizationRule(view: .geoPoints, commands: ["GEOPOS"], isDefault: true),
        RedisVisualizationRule(view: .geoPoints, commands: ["FT.SEARCH", "FT.AGGREGATE", "FT.HYBRID"], anyPatterns: searchGeoPatterns, isDefault: false),
    ]
}
