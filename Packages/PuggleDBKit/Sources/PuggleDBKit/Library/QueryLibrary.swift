import Foundation

/// Where a saved query runs: a connection (by ID, with its name for when it's gone), a database, and a collection
/// (none for a shell script, which runs on a database).
public struct QueryTarget: Hashable, Sendable, Codable {
    public var connectionID: ConnectionProfile.ID?
    public var connectionName: String
    public var database: String
    public var collection: String?

    public init(connectionID: ConnectionProfile.ID?, connectionName: String, database: String, collection: String? = nil) {
        self.connectionID = connectionID
        self.connectionName = connectionName
        self.database = database
        self.collection = collection
    }

    /// "Pug Shop › shop.orders", or "Pug Shop › shop" for a database.
    public var description: String {
        connectionName + " › " + database + (collection.map { "." + $0 } ?? "")
    }
}

/// What a saved query (or a history entry) holds: a find as the query bar had it, an aggregation as the aggregation
/// editor had it, a shell script, SQL, Redis commands or a Redis search, T-SQL, MySQL’s SQL, SQLite’s, Snowflake’s, Amazon
/// Redshift’s, or Amazon DynamoDB’s PartiQL or a DynamoDB Query or Scan.
public enum QueryBody: Hashable, Sendable {
    case find(QueryText)
    case aggregation(AggregationQuery)
    case script(String)
    case sql(String)
    /// SQL run on a PostgreSQL connection, as written.
    case postgreSQL(String)
    /// Commands run in a Redis connection's Workbench, as written (one or more lines).
    case redis(String)
    /// A search on a Redis search index, written by hand or built in the visual query builder.
    case redisSearch(RedisSavedSearch)
    /// SQL run on a SQL Server or Azure SQL Database connection, as written (one batch or a script of several).
    case sqlServer(String)
    /// SQL run on an Amazon Aurora MySQL or MySQL connection, as written (one statement or a script of several).
    case mySQL(String)
    /// SQL run on a SQLite connection, as written (one statement or a script of several).
    case sqlite(String)
    /// SQL run on a Snowflake connection, as written (one statement or a script of several).
    case snowflake(String)
    /// SQL run on an Amazon Redshift connection, as written (one statement or a script of several).
    case redshift(String)
    /// PartiQL run on an Amazon DynamoDB connection, as written (one statement or a script of several).
    case dynamoDBPartiQL(String)
    /// A Query or a Scan on an Amazon DynamoDB table, as the request builder had it.
    case dynamoDBRequest(DynamoDBSavedRequest)

    public enum Kind: String, Hashable, Sendable, Codable, CaseIterable {
        case find, aggregation, script, sql, postgreSQL, redis, redisSearch, sqlServer, mySQL, sqlite, snowflake, redshift, dynamoDBPartiQL
        case dynamoDBRequest

        public var displayName: String {
            switch self {
            case .find: "Collection Query"
            case .aggregation: "Aggregation"
            case .script: "Shell Script"
            case .sql: "SQL Query"
            case .postgreSQL: "PostgreSQL Query"
            case .redis: "Redis Commands"
            case .redisSearch: "Redis Search"
            case .sqlServer: "SQL Server Query"
            case .mySQL: "MySQL Query"
            case .sqlite: "SQLite Query"
            case .snowflake: "Snowflake Query"
            case .redshift: "Amazon Redshift Query"
            case .dynamoDBPartiQL: "DynamoDB PartiQL"
            case .dynamoDBRequest: "DynamoDB Query or Scan"
            }
        }
    }

    public var kind: Kind {
        switch self {
        case .find: .find
        case .aggregation: .aggregation
        case .script: .script
        case .sql: .sql
        case .postgreSQL: .postgreSQL
        case .redis: .redis
        case .redisSearch: .redisSearch
        case .sqlServer: .sqlServer
        case .mySQL: .mySQL
        case .sqlite: .sqlite
        case .snowflake: .snowflake
        case .redshift: .redshift
        case .dynamoDBPartiQL: .dynamoDBPartiQL
        case .dynamoDBRequest: .dynamoDBRequest
        }
    }

    /// The query as text, for previews and search: the find's fields, the pipeline, or the script.
    public var text: String {
        switch self {
        case .find(let query):
            var lines = [query.filter.isEmpty ? "{}" : query.filter]
            if !query.projection.isEmpty { lines.append("projection: " + query.projection) }
            if !query.sort.isEmpty { lines.append("sort: " + query.sort) }
            if !query.skip.isEmpty { lines.append("skip: " + query.skip) }
            if !query.limit.isEmpty { lines.append("limit: " + query.limit) }
            return lines.joined(separator: "\n")
        case .aggregation(let aggregation):
            let stages = aggregation.stages.map { stage in
                (stage.isEnabled ? "" : "// ") + "{ " + stage.operatorName + ": " + stage.body.replacingOccurrences(of: "\n", with: " ") + " }"
            }
            return stages.isEmpty ? "[]" : "[\n  " + stages.joined(separator: ",\n  ") + "\n]"
        case .script(let script), .sql(let script), .postgreSQL(let script), .redis(let script), .sqlServer(let script), .mySQL(let script),
             .sqlite(let script), .snowflake(let script), .redshift(let script), .dynamoDBPartiQL(let script):
            return script
        case .dynamoDBRequest(let request):
            return request.text
        case .redisSearch(let search):
            return search.command
        }
    }
}

extension QueryBody: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind, find, aggregation, script, sql, postgreSQL, redis, redisSearch, sqlServer, mySQL, sqlite, snowflake, redshift, dynamoDBPartiQL
        case dynamoDBRequest
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .kind) {
        case .find: self = .find(try container.decode(QueryText.self, forKey: .find))
        case .aggregation: self = .aggregation(try container.decode(AggregationQuery.self, forKey: .aggregation))
        case .script: self = .script(try container.decode(String.self, forKey: .script))
        case .sql: self = .sql(try container.decode(String.self, forKey: .sql))
        case .postgreSQL: self = .postgreSQL(try container.decode(String.self, forKey: .postgreSQL))
        case .redis: self = .redis(try container.decode(String.self, forKey: .redis))
        case .redisSearch: self = .redisSearch(try container.decode(RedisSavedSearch.self, forKey: .redisSearch))
        case .sqlServer: self = .sqlServer(try container.decode(String.self, forKey: .sqlServer))
        case .mySQL: self = .mySQL(try container.decode(String.self, forKey: .mySQL))
        case .sqlite: self = .sqlite(try container.decode(String.self, forKey: .sqlite))
        case .snowflake: self = .snowflake(try container.decode(String.self, forKey: .snowflake))
        case .redshift: self = .redshift(try container.decode(String.self, forKey: .redshift))
        case .dynamoDBPartiQL: self = .dynamoDBPartiQL(try container.decode(String.self, forKey: .dynamoDBPartiQL))
        case .dynamoDBRequest: self = .dynamoDBRequest(try container.decode(DynamoDBSavedRequest.self, forKey: .dynamoDBRequest))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(kind, forKey: .kind)
        switch self {
        case .find(let query): try container.encode(query, forKey: .find)
        case .aggregation(let aggregation): try container.encode(aggregation, forKey: .aggregation)
        case .script(let script): try container.encode(script, forKey: .script)
        case .sql(let sql): try container.encode(sql, forKey: .sql)
        case .postgreSQL(let sql): try container.encode(sql, forKey: .postgreSQL)
        case .redis(let commands): try container.encode(commands, forKey: .redis)
        case .redisSearch(let search): try container.encode(search, forKey: .redisSearch)
        case .sqlServer(let sql): try container.encode(sql, forKey: .sqlServer)
        case .mySQL(let sql): try container.encode(sql, forKey: .mySQL)
        case .sqlite(let sql): try container.encode(sql, forKey: .sqlite)
        case .snowflake(let sql): try container.encode(sql, forKey: .snowflake)
        case .redshift(let sql): try container.encode(sql, forKey: .redshift)
        case .dynamoDBPartiQL(let statements): try container.encode(statements, forKey: .dynamoDBPartiQL)
        case .dynamoDBRequest(let request): try container.encode(request, forKey: .dynamoDBRequest)
        }
    }
}

/// A saved search on a Redis search index: the command the Workbench runs, and the visual builder's state when it was
/// built there. Its target's `collection` is the index's name.
public struct RedisSavedSearch: Hashable, Sendable, Codable {
    /// The index it searches.
    public var index: String
    /// The `FT.SEARCH` or `FT.AGGREGATE` command, as a line.
    public var command: String
    /// The visual query builder's state (its own JSON), so the search reopens in the builder; nil for one written by
    /// hand.
    public var builder: Data?

    public init(index: String, command: String, builder: Data? = nil) {
        self.index = index
        self.command = command
        self.builder = builder
    }
}

/// A query kept in the library, with its name, folder and (if it was saved with one) target.
public struct SavedQuery: Identifiable, Hashable, Sendable, Codable {
    public var id: UUID
    public var name: String
    public var folderID: UUID?
    public var body: QueryBody
    public var target: QueryTarget?
    public var created: Date
    public var modified: Date

    public init(id: UUID = UUID(), name: String, folderID: UUID? = nil, body: QueryBody, target: QueryTarget? = nil, created: Date = Date(), modified: Date? = nil) {
        self.id = id
        self.name = name
        self.folderID = folderID
        self.body = body
        self.target = target
        self.created = created
        self.modified = modified ?? created
    }
}

/// A folder of saved queries; folders can hold folders.
public struct QueryFolder: Identifiable, Hashable, Sendable, Codable {
    public var id: UUID
    public var name: String
    public var parentID: UUID?

    public init(id: UUID = UUID(), name: String, parentID: UUID? = nil) {
        self.id = id
        self.name = name
        self.parentID = parentID
    }
}

/// The saved queries, in folders: finds, aggregations and shell scripts, each optionally with where it runs.
public struct QueryLibrary: Hashable, Sendable, Codable {
    public var folders: [QueryFolder]
    public var queries: [SavedQuery]

    public init(folders: [QueryFolder] = [], queries: [SavedQuery] = []) {
        self.folders = folders
        self.queries = queries
    }

    public subscript(id: UUID) -> SavedQuery? {
        queries.first { $0.id == id }
    }

    /// Adds the query, or replaces the one with its ID (its modification date set to `now`).
    public mutating func save(_ query: SavedQuery, now: Date = Date()) {
        var query = query
        if let index = queries.firstIndex(where: { $0.id == query.id }) {
            query.modified = now
            queries[index] = query
        } else {
            queries.append(query)
        }
    }

    public mutating func remove(_ ids: Set<UUID>) {
        queries.removeAll { ids.contains($0.id) }
    }

    /// A copy of the query beside it, named so it doesn't repeat a name in that folder.
    @discardableResult
    public mutating func duplicate(_ id: UUID, now: Date = Date()) -> SavedQuery? {
        guard let original = self[id] else { return nil }
        var copy = original
        copy.id = UUID()
        copy.name = unusedName(original.name + " copy", in: original.folderID)
        copy.created = now
        copy.modified = now
        queries.append(copy)
        return copy
    }

    /// Moves queries into a folder (nil: the top level).
    public mutating func move(_ ids: Set<UUID>, to folderID: UUID?) {
        for index in queries.indices where ids.contains(queries[index].id) {
            queries[index].folderID = folderID
        }
    }

    @discardableResult
    public mutating func addFolder(named name: String, in parentID: UUID? = nil) -> QueryFolder {
        let folder = QueryFolder(name: unusedFolderName(name, in: parentID), parentID: parentID)
        folders.append(folder)
        return folder
    }

    public mutating func renameFolder(_ id: UUID, to name: String) {
        guard let index = folders.firstIndex(where: { $0.id == id }) else { return }
        folders[index].name = name
    }

    /// Removes a folder; what was in it (queries and folders) moves up to its parent.
    public mutating func removeFolder(_ id: UUID) {
        guard let folder = folders.first(where: { $0.id == id }) else { return }
        for index in folders.indices where folders[index].parentID == id { folders[index].parentID = folder.parentID }
        for index in queries.indices where queries[index].folderID == id { queries[index].folderID = folder.parentID }
        folders.removeAll { $0.id == id }
    }

    /// A folder's folders and queries, each by name (ignoring case).
    public func contents(of folderID: UUID?) -> (folders: [QueryFolder], queries: [SavedQuery]) {
        let folders = folders.filter { $0.parentID == folderID }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let queries = queries.filter { $0.folderID == folderID }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return (folders, queries)
    }

    /// The queries in a folder and every folder inside it (all of them for nil).
    public func queries(within folderID: UUID?) -> [SavedQuery] {
        guard let folderID else { return queries }
        var inside: Set<UUID> = [folderID]
        var changed = true
        while changed {
            changed = false
            for folder in folders where !inside.contains(folder.id) && folder.parentID.map(inside.contains) == true {
                inside.insert(folder.id)
                changed = true
            }
        }
        return queries.filter { $0.folderID.map(inside.contains) == true }
    }

    /// The queries whose name, text or target contains `text`, ignoring case and accents (all of them for "").
    public func search(_ text: String, within folderID: UUID? = nil, kind: QueryBody.Kind? = nil) -> [SavedQuery] {
        let wanted = text.trimmingCharacters(in: .whitespaces)
        return queries(within: folderID)
            .filter { kind == nil || $0.body.kind == kind }
            .filter { query in
                wanted.isEmpty || [query.name, query.body.text, query.target?.description ?? ""].contains {
                    $0.range(of: wanted, options: [.caseInsensitive, .diacriticInsensitive]) != nil
                }
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// `name`, or `name 2`, `name 3`… so it doesn't repeat a query's name in the folder.
    public func unusedName(_ name: String, in folderID: UUID?) -> String {
        let taken = Set(queries.filter { $0.folderID == folderID }.map(\.name))
        return Self.unused(name, taken: taken)
    }

    private func unusedFolderName(_ name: String, in parentID: UUID?) -> String {
        Self.unused(name, taken: Set(folders.filter { $0.parentID == parentID }.map(\.name)))
    }

    private static func unused(_ name: String, taken: Set<String>) -> String {
        guard taken.contains(name) else { return name }
        var number = 2
        while taken.contains("\(name) \(number)") { number += 1 }
        return "\(name) \(number)"
    }
}

/// Every query run, newest first: finds from collection tabs, aggregations and shell scripts, each with where it ran.
/// Running the same query on the same target again moves it to the top rather than adding it twice.
public struct QueryHistory: Hashable, Sendable, Codable {
    public struct Entry: Identifiable, Hashable, Sendable, Codable {
        public var id: UUID
        public var ranAt: Date
        public var body: QueryBody
        public var target: QueryTarget

        public init(id: UUID = UUID(), ranAt: Date, body: QueryBody, target: QueryTarget) {
            self.id = id
            self.ranAt = ranAt
            self.body = body
            self.target = target
        }
    }

    /// How many entries are kept; the oldest go first.
    public static let limit = 500

    public private(set) var entries: [Entry]

    public init(entries: [Entry] = []) {
        self.entries = Array(entries.prefix(Self.limit))
    }

    public mutating func record(_ body: QueryBody, target: QueryTarget, at date: Date = Date()) {
        entries.removeAll { $0.body == body && Self.sameTarget($0.target, target) }
        entries.insert(Entry(ranAt: date, body: body, target: target), at: 0)
        if entries.count > Self.limit { entries.removeLast(entries.count - Self.limit) }
    }

    public mutating func remove(_ ids: Set<UUID>) {
        entries.removeAll { ids.contains($0.id) }
    }

    public mutating func clear() {
        entries = []
    }

    /// The entries of a kind (all kinds for nil), on a database and collection if given, whose text contains `text`
    /// (ignoring case and accents), newest first.
    public func entries(matching text: String = "", kind: QueryBody.Kind? = nil, database: String? = nil, collection: String? = nil) -> [Entry] {
        let wanted = text.trimmingCharacters(in: .whitespaces)
        return entries.filter { entry in
            (kind == nil || entry.body.kind == kind)
                && (database == nil || entry.target.database == database)
                && (collection == nil || entry.target.collection == collection)
                && (wanted.isEmpty || entry.body.text.range(of: wanted, options: [.caseInsensitive, .diacriticInsensitive]) != nil)
        }
    }

    /// The same place: the same connection (by ID when both have one, else by name), database and collection.
    private static func sameTarget(_ lhs: QueryTarget, _ rhs: QueryTarget) -> Bool {
        let sameConnection = (lhs.connectionID != nil && rhs.connectionID != nil) ? lhs.connectionID == rhs.connectionID : lhs.connectionName == rhs.connectionName
        return sameConnection && lhs.database == rhs.database && lhs.collection == rhs.collection
    }
}
