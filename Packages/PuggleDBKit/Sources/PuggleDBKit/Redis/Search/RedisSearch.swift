import Foundation

// MARK: Browsing by values

/// A page of keys a search found, for the key browser’s “search by values” mode. Types aren’t looked up here; the
/// browser asks for each key’s type as it shows it.
public struct RedisSearchBrowsePage: Hashable, Sendable {
    /// The keys, in the order the search returned them.
    public var keys: [RedisKey]
    /// How many documents match in all.
    public var total: Int64
    /// Where this page started.
    public var offset: Int
    /// Where the next page starts; nil when every match has been read, or the server’s maximum has been reached.
    public var nextOffset: Int?
    /// The server’s maximum results at once, read for this page; nil when it has none or won’t say.
    public var maxResults: Int?

    public init(keys: [RedisKey], total: Int64, offset: Int, nextOffset: Int?, maxResults: Int?) {
        self.keys = keys
        self.total = total
        self.offset = offset
        self.nextOffset = nextOffset
        self.maxResults = maxResults
    }

    /// Whether paging stopped at the server’s maximum before reaching the last match.
    public var isCapped: Bool {
        guard let maxResults, nextOffset == nil else { return false }
        return Int64(offset + keys.count) < total && offset + keys.count >= maxResults
    }
}

// MARK: Replies the Workbench can show

/// A search command’s reply, read for showing: a table for searches, aggregations and hybrid searches, the index’s
/// details for `FT.INFO`, a tree for `FT.EXPLAIN` and `FT.PROFILE`, a list for `FT._LIST` and `FT.TAGVALS`, and points
/// for GEO searches.
public enum RedisSearchReply: Hashable, Sendable {
    /// `FT.SEARCH`’s documents.
    case search(RedisSearchResult)
    /// `FT.AGGREGATE`’s or `FT.CURSOR READ`’s rows.
    case aggregate(RedisAggregateResult)
    /// `FT.HYBRID`’s rows.
    case hybrid(RedisSearchHybridResult)
    /// `FT.INFO`’s details.
    case info(RedisIndexInfo)
    /// `FT.EXPLAIN`’s or `FT.EXPLAINCLI`’s plan.
    case plan(RedisSearchPlanNode)
    /// `FT.PROFILE`’s results and profile.
    case profile(RedisSearchProfile)
    /// `FT._LIST`’s index names.
    case indexNames([String])
    /// `FT.TAGVALS`’s values.
    case tagValues([Data])
    /// A GEO command’s places.
    case geo([RedisGeoPoint])
}

// MARK: Running searches

/// Runs searches, aggregations and hybrid searches, reads aggregation cursors, explains and profiles queries, and
/// pages through keys for the key browser. Everything runs in database 0, the only one search indexes read; server
/// errors come back as `RedisSearchError`, with advice.
public enum RedisSearch {
    /// How many keys a page of “search by values” holds.
    public static let browsePageSize = 500

    /// Runs an `FT.SEARCH` command and reads its results.
    public static func search(_ command: RedisCommand, session: any RedisSession) async throws -> RedisSearchResult {
        do {
            return try RedisSearchResult(reply: try await session.send(command, database: RedisIndexes.database), command: command)
        } catch {
            throw RedisSearchError.wrapping(error, command: command)
        }
    }

    /// Runs an `FT.AGGREGATE` command and reads its rows. With `WITHCURSOR`, the cursor comes back with the page; in a
    /// cluster the aggregation runs on the first primary, so the cursor’s reads can go back to it.
    public static func aggregate(_ command: RedisCommand, session: any RedisSession) async throws -> RedisAggregatePage {
        let index = command.arguments.count > 1 ? String(decoding: command.arguments[1], as: UTF8.self) : ""
        let wantsCursor = command.arguments.dropFirst(3).contains { String(decoding: $0, as: UTF8.self).uppercased() == "WITHCURSOR" }
        do {
            var node: RedisNode?
            let reply: RedisValue
            if wantsCursor, await session.topology.isCluster, let first = await session.primaries.first {
                node = first
                reply = try await session.send(command, database: RedisIndexes.database, on: first)
            } else {
                reply = try await session.send(command, database: RedisIndexes.database)
            }
            let result = try RedisAggregateResult(reply: reply)
            let cursor = result.hasMore ? result.cursorID.map { RedisSearchCursor(index: index, id: $0, node: node) } : nil
            return RedisAggregatePage(result: result, cursor: cursor)
        } catch {
            throw RedisSearchError.wrapping(error, command: command)
        }
    }

    /// Reads a cursor’s next rows (`FT.CURSOR READ`), `count` at most (the cursor’s own count when nil).
    public static func readCursor(_ cursor: RedisSearchCursor, count: Int? = nil, session: any RedisSession) async throws -> RedisAggregatePage {
        var arguments: [RedisArgument] = ["READ", RedisArgument(cursor.index), RedisArgument(cursor.id)]
        if let count { arguments += ["COUNT", RedisArgument(count)] }
        let command = RedisCommand("FT.CURSOR", arguments: arguments)
        do {
            let reply = if let node = cursor.node {
                try await session.send(command, database: RedisIndexes.database, on: node)
            } else {
                try await session.send(command, database: RedisIndexes.database)
            }
            let result = try RedisAggregateResult(reply: reply)
            var next: RedisSearchCursor?
            if result.hasMore, let id = result.cursorID { next = RedisSearchCursor(index: cursor.index, id: id, node: cursor.node) }
            return RedisAggregatePage(result: result, cursor: next)
        } catch {
            throw RedisSearchError.wrapping(error, command: command)
        }
    }

    /// Closes a cursor before its rows run out (`FT.CURSOR DEL`). A cursor that has already closed is no error.
    public static func deleteCursor(_ cursor: RedisSearchCursor, session: any RedisSession) async throws {
        let command = RedisCommand("FT.CURSOR", "DEL", RedisArgument(cursor.index), RedisArgument(cursor.id))
        do {
            if let node = cursor.node {
                _ = try await session.send(command, database: RedisIndexes.database, on: node)
            } else {
                _ = try await session.send(command, database: RedisIndexes.database)
            }
        } catch let error as RedisError where RedisSearchError(error).kind == .cursorNotFound {
            return
        } catch {
            throw RedisSearchError.wrapping(error, command: command)
        }
    }

    /// Runs an `FT.HYBRID` command (Redis 8.4 and later) and reads its rows.
    public static func hybrid(_ command: RedisCommand, session: any RedisSession) async throws -> RedisSearchHybridResult {
        do {
            return try RedisSearchHybridResult(reply: try await session.send(command, database: RedisIndexes.database))
        } catch {
            throw RedisSearchError.wrapping(error, command: command)
        }
    }

    // MARK: Explaining and profiling

    /// `FT.EXPLAIN index query [PARAMS …] [DIALECT n]` for an `FT.SEARCH` or `FT.AGGREGATE` command, keeping its
    /// parameters and dialect, which change how the query reads; nil for other commands. It works on the command’s
    /// arguments, so a quoted index name with spaces stays whole.
    public static func explainCommand(for command: RedisCommand) -> RedisCommand? {
        guard ["FT.SEARCH", "FT.AGGREGATE"].contains(command.name), command.arguments.count >= 3 else { return nil }
        let rest = Array(command.arguments.dropFirst(3))
        let options = command.name == "FT.SEARCH" ? try? RedisSearchCommandReading.searchOptions(rest)
            : try? RedisSearchCommandReading.aggregateOptions(rest)
        var arguments = [Data("FT.EXPLAIN".utf8), command.arguments[1], command.arguments[2]]
        for option in options ?? [] where option.name == "PARAMS" || option.name == "DIALECT" {
            arguments += [Data(option.name.utf8)] + option.arguments
        }
        return RedisCommand(arguments: arguments)
    }

    /// `FT.PROFILE index SEARCH|AGGREGATE|HYBRID [LIMITED] QUERY …` for an `FT.SEARCH`, `FT.AGGREGATE` or `FT.HYBRID`
    /// command, with everything after its index; nil for other commands. `LIMITED` leaves out the details of
    /// reading the index, which makes big profiles easier to read.
    public static func profileCommand(for command: RedisCommand, limited: Bool = false) -> RedisCommand? {
        let kinds = ["FT.SEARCH": "SEARCH", "FT.AGGREGATE": "AGGREGATE", "FT.HYBRID": "HYBRID"]
        guard let kind = kinds[command.name], command.arguments.count >= 3 else { return nil }
        var arguments = [Data("FT.PROFILE".utf8), command.arguments[1], Data(kind.utf8)]
        if limited { arguments.append(Data("LIMITED".utf8)) }
        arguments.append(Data("QUERY".utf8))
        arguments += command.arguments.dropFirst(2)
        return RedisCommand(arguments: arguments)
    }

    /// The query plan for an index and query (`FT.EXPLAIN`), with its parameters and dialect.
    public static func explain(index: String, query: String, parameters: [(name: String, value: Data)] = [], dialect: Int? = nil,
                               session: any RedisSession) async throws -> RedisSearchPlanNode {
        var arguments: [RedisArgument] = [RedisArgument(index), RedisArgument(query)]
        if !parameters.isEmpty {
            arguments += ["PARAMS", RedisArgument(parameters.count * 2)]
            for parameter in parameters { arguments += [RedisArgument(parameter.name), RedisArgument(parameter.value)] }
        }
        if let dialect { arguments += ["DIALECT", RedisArgument(dialect)] }
        return try await explain(RedisCommand("FT.EXPLAIN", arguments: arguments), session: session)
    }

    /// Runs an `FT.EXPLAIN` or `FT.EXPLAINCLI` command, or explains an `FT.SEARCH` or `FT.AGGREGATE` command’s query,
    /// and reads the plan.
    public static func explain(_ command: RedisCommand, session: any RedisSession) async throws -> RedisSearchPlanNode {
        let explain = ["FT.EXPLAIN", "FT.EXPLAINCLI"].contains(command.name) ? command : explainCommand(for: command)
        guard let explain else { throw RedisSearchError(RedisError(message: "ERR Only FT.SEARCH and FT.AGGREGATE queries can be explained.")) }
        do {
            let reply = try await session.send(explain, database: RedisIndexes.database)
            guard let plan = RedisSearchPlan.parse(reply) else { throw RedisSearchReplyReading.invalid("the plan") }
            return plan
        } catch {
            throw RedisSearchError.wrapping(error, command: explain)
        }
    }

    /// Runs an `FT.PROFILE` command, or profiles an `FT.SEARCH`, `FT.AGGREGATE` or `FT.HYBRID` command, and reads the
    /// results and profile.
    public static func profile(_ command: RedisCommand, limited: Bool = false, session: any RedisSession) async throws -> RedisSearchProfile {
        let profile = command.name == "FT.PROFILE" ? command : profileCommand(for: command, limited: limited)
        guard let profile else {
            throw RedisSearchError(RedisError(message: "ERR Only FT.SEARCH, FT.AGGREGATE and FT.HYBRID commands can be profiled."))
        }
        do {
            return try RedisSearchProfile(reply: try await session.send(profile, database: RedisIndexes.database), command: profile)
        } catch {
            throw RedisSearchError.wrapping(error, command: profile)
        }
    }

    // MARK: Browsing

    /// One page of keys whose values match a query (`FT.SEARCH index query NOCONTENT LIMIT offset count`), for the key
    /// browser. An empty query searches for everything (`*`). The server’s maximum results is read anew for each page,
    /// and paging stops there rather than asking past it.
    public static func browse(index: String, query: String, offset: Int = 0, limit: Int = browsePageSize, dialect: Int? = nil,
                              session: any RedisSession) async throws -> RedisSearchBrowsePage {
        let maximum = (try? await RedisIndexes.maxSearchResults(session: session)) ?? nil
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "*" : query
        let start = max(0, offset)
        var count = max(0, limit)
        if let maximum { count = min(count, max(0, maximum - start)) }
        // Past the maximum, LIMIT 0 0 still says how many match.
        var arguments: [RedisArgument] = [RedisArgument(index), RedisArgument(text), "NOCONTENT", "LIMIT", RedisArgument(count == 0 ? 0 : start),
                                          RedisArgument(count)]
        if let dialect { arguments += ["DIALECT", RedisArgument(dialect)] }
        let result = try await search(RedisCommand("FT.SEARCH", arguments: arguments), session: session)
        let keys = count == 0 ? [] : result.documents.map(\.key)
        let end = start + keys.count
        let last = maximum.map { min(Int64($0), result.total) } ?? result.total
        let next = !keys.isEmpty && Int64(end) < last ? end : nil
        return RedisSearchBrowsePage(keys: keys, total: result.total, offset: start, nextOffset: next, maxResults: maximum)
    }

    // MARK: Reading replies for the Workbench

    /// The reply to a search command, read for showing; nil for commands it has no view for (or a reply it can’t
    /// read, which then shows as text).
    public static func interpret(_ reply: RedisValue, for command: RedisCommand) -> RedisSearchReply? {
        guard reply.error == nil else { return nil }
        switch command.name {
        case "FT.SEARCH": return (try? RedisSearchResult(reply: reply, command: command)).map(RedisSearchReply.search)
        case "FT.AGGREGATE": return (try? RedisAggregateResult(reply: reply)).map(RedisSearchReply.aggregate)
        case "FT.CURSOR":
            guard command.arguments.count > 1, String(decoding: command.arguments[1], as: UTF8.self).uppercased() == "READ" else { return nil }
            return (try? RedisAggregateResult(reply: reply)).map(RedisSearchReply.aggregate)
        case "FT.HYBRID": return (try? RedisSearchHybridResult(reply: reply)).map(RedisSearchReply.hybrid)
        case "FT.INFO": return (try? RedisIndexInfo(reply: reply)).map(RedisSearchReply.info)
        case "FT.EXPLAIN", "FT.EXPLAINCLI": return RedisSearchPlan.parse(reply).map(RedisSearchReply.plan)
        case "FT.PROFILE": return (try? RedisSearchProfile(reply: reply, command: command)).map(RedisSearchReply.profile)
        case "FT._LIST": return .indexNames((reply.elements ?? []).compactMap(\.string))
        case "FT.TAGVALS": return .tagValues((reply.elements ?? []).compactMap(\.data))
        default: return RedisGeo.points(for: command, reply: reply).map(RedisSearchReply.geo)
        }
    }
}
