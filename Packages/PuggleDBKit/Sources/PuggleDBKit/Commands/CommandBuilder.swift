import Foundation

/// Command documents as pure functions; the client adds `$db` (and `$readPreference` where a
/// read needs it) when it sends them. Every command the app builds carries a `comment`, and every
/// command the server lets time out carries a `maxTimeMS`. The command name is always the first key.
public enum CommandBuilder {
    /// Marks the app's operations in the server's logs, profiler and `currentOp`.
    public static let defaultComment = "PuggleDB"
    /// A page query's limit when the query doesn't set one.
    public static let defaultFindMaxTimeMS = 60_000
    /// The count runs next to the page; past this the pager says "of many".
    public static let countMaxTimeMS = 10_000
    /// Listings, pings and cursor cleanup.
    public static let metadataMaxTimeMS = 15_000

    /// One page, or nil for an empty window: a `find` limit of 0 would mean no limit at all.
    /// `batchSize` is one more than the limit: when the page fills, the server then knows the
    /// limit is reached and closes the cursor. With `batchSize == limit`, a sorted find leaves an
    /// idle cursor open on the server (seen on mongod 8.2).
    public static func find(_ collection: String, spec: QuerySpec, window: PageWindow) -> BSONDocument? {
        guard !window.isEmpty else { return nil }
        var command: BSONDocument = ["find": .string(collection), "filter": .document(spec.filter)]
        if let sort = spec.sort { command["sort"] = .document(sort) }
        if let projection = spec.projection { command["projection"] = .document(projection) }
        if let hint = spec.hint { command["hint"] = hint.bsonValue }
        if window.skip > 0 { command["skip"] = .integer(window.skip) }
        command["limit"] = .integer(window.limit)
        command["batchSize"] = .integer(window.limit + 1)
        if let collation = spec.collation { command["collation"] = .document(collation) }
        if let allowDiskUse = spec.allowDiskUse { command["allowDiskUse"] = .bool(allowDiskUse) }
        command["maxTimeMS"] = .integer(spec.maxTimeMS ?? defaultFindMaxTimeMS)
        command["comment"] = .string(spec.comment ?? defaultComment)
        return command
    }

    /// The rest of a page when a 16 MiB batch held fewer documents than the page. No
    /// `maxTimeMS`: the server rejects it on a cursor that isn't tailable and awaitData.
    public static func getMore(cursorID: Int64, collection: String, batchSize: Int, comment: String = defaultComment) -> BSONDocument {
        [
            "getMore": .int64(cursorID),
            "collection": .string(collection),
            "batchSize": .integer(batchSize),
            "comment": .string(comment),
        ]
    }

    /// Closes cursors a page no longer needs, and cursors left open by a cancel.
    public static func killCursors(_ collection: String, cursorIDs: [Int64]) -> BSONDocument {
        [
            "killCursors": .string(collection),
            "cursors": .array(cursorIDs.map(BSONValue.int64)),
            "maxTimeMS": .integer(metadataMaxTimeMS),
            "comment": .string(defaultComment),
        ]
    }

    /// Results inside the user's skip and limit. An empty filter is answered from the
    /// collection's metadata, so it's instant even on large collections.
    public static func count(_ collection: String, spec: QuerySpec) -> BSONDocument {
        var command: BSONDocument = ["count": .string(collection), "query": .document(spec.filter)]
        if spec.skip > 0 { command["skip"] = .integer(spec.skip) }
        // A limit of 0 or less means no limit, as it does for the pages.
        if let limit = spec.limit, limit > 0 { command["limit"] = .integer(limit) }
        if let hint = spec.hint { command["hint"] = hint.bsonValue }
        if let collation = spec.collation { command["collation"] = .document(collation) }
        // No limit (0) and longer ones are still capped: the count only helps the pager.
        let requested = spec.maxTimeMS.flatMap { $0 > 0 ? $0 : nil } ?? countMaxTimeMS
        command["maxTimeMS"] = .integer(min(requested, countMaxTimeMS))
        command["comment"] = .string(spec.comment ?? defaultComment)
        return command
    }

    /// The databases with their sizes. `authorizedDatabases` lets a user without the
    /// `listDatabases` privilege see the databases they can use. `nameOnly` skips the sizes,
    /// which needs no locks: the fallback when sizes are refused.
    public static func listDatabases(nameOnly: Bool = false) -> BSONDocument {
        [
            "listDatabases": .int32(1),
            "nameOnly": .bool(nameOnly),
            "authorizedDatabases": .bool(true),
            "maxTimeMS": .integer(metadataMaxTimeMS),
            "comment": .string(defaultComment),
        ]
    }

    /// Collections, views and time-series collections with their options. `authorizedCollections`
    /// (which the server honors with `nameOnly`) lets a user without the `listCollections`
    /// privilege see the collections they can use: the fallback when the full listing is refused.
    public static func listCollections(nameOnly: Bool = false) -> BSONDocument {
        [
            "listCollections": .int32(1),
            "nameOnly": .bool(nameOnly),
            "authorizedCollections": .bool(true),
            "cursor": .document([:]),
            "maxTimeMS": .integer(metadataMaxTimeMS),
            "comment": .string(defaultComment),
        ]
    }

    /// A collection's indexes, as `{ v, key, name, … }` documents.
    public static func listIndexes(_ collection: String) -> BSONDocument {
        [
            "listIndexes": .string(collection),
            "cursor": .document([:]),
            "maxTimeMS": .integer(metadataMaxTimeMS),
            "comment": .string(defaultComment),
        ]
    }

    /// A collection's statistics: its size, document count, storage and index sizes.
    public static func collStats(_ collection: String) -> BSONDocument {
        [
            "collStats": .string(collection),
            "maxTimeMS": .integer(metadataMaxTimeMS),
            "comment": .string(defaultComment),
        ]
    }

    /// An aggregation, its first batch at the server's default size.
    public static func aggregate(_ collection: String, pipeline: [BSONDocument], maxTimeMS: Int = defaultFindMaxTimeMS) -> BSONDocument {
        [
            "aggregate": .string(collection),
            "pipeline": .array(pipeline.map(BSONValue.document)),
            "cursor": .document([:]),
            "maxTimeMS": .integer(maxTimeMS),
            "comment": .string(defaultComment),
        ]
    }

    /// An aggregation with its options (only those set are sent), its first batch `batchSize` documents, or the
    /// server's default when nil.
    public static func aggregate(_ collection: String, pipeline: [BSONDocument], options: AggregateOptions, batchSize: Int? = nil) -> BSONDocument {
        var command: BSONDocument = ["aggregate": .string(collection), "pipeline": .array(pipeline.map(BSONValue.document))]
        command["cursor"] = .document(batchSize.map { ["batchSize": .integer($0)] } ?? [:])
        if let allowDiskUse = options.allowDiskUse { command["allowDiskUse"] = .bool(allowDiskUse) }
        if let collation = options.collation { command["collation"] = .document(collation) }
        if let hint = options.hint { command["hint"] = hint.bsonValue }
        command["maxTimeMS"] = .integer(options.maxTimeMS ?? defaultFindMaxTimeMS)
        command["comment"] = .string(options.comment ?? defaultComment)
        return command
    }

    /// One page of a pipeline's results: its own stages, then `$skip` and `$limit` for the window.
    public static func pagedPipeline(_ pipeline: [BSONDocument], window: PageWindow) -> [BSONDocument] {
        var stages = pipeline
        if window.skip > 0 { stages.append(["$skip": .integer(window.skip)]) }
        stages.append(["$limit": .integer(window.limit)])
        return stages
    }

    /// The pipeline counting its results: one `{ count: n }` document, or none when there are no results.
    public static func countingPipeline(_ pipeline: [BSONDocument]) -> [BSONDocument] {
        pipeline + [["$count": .string("count")]]
    }

    /// The plan of an aggregation, with its options.
    public static func explainAggregate(_ collection: String, pipeline: [BSONDocument], options: AggregateOptions, verbosity: ExplainVerbosity) -> BSONDocument {
        var aggregate = aggregate(collection, pipeline: pipeline, options: options)
        aggregate["comment"] = nil
        return [
            "explain": .document(aggregate),
            "verbosity": .string(verbosity.rawValue),
            "comment": .string(options.comment ?? defaultComment),
        ]
    }

    /// Whether a pipeline writes its results (`$out` or `$merge`, always its last stage), which
    /// makes the aggregation a write.
    public static func pipelineWrites(_ pipeline: [BSONDocument]) -> Bool {
        guard let stage = pipeline.last?.keys.first else { return false }
        return stage == "$out" || stage == "$merge"
    }

    /// The plan of the query `spec` describes: its whole skip and limit, not a page of it.
    public static func explain(_ collection: String, spec: QuerySpec, verbosity: ExplainVerbosity) -> BSONDocument {
        var find: BSONDocument = ["find": .string(collection), "filter": .document(spec.filter)]
        if let sort = spec.sort { find["sort"] = .document(sort) }
        if let projection = spec.projection { find["projection"] = .document(projection) }
        if let hint = spec.hint { find["hint"] = hint.bsonValue }
        if spec.skip > 0 { find["skip"] = .integer(spec.skip) }
        if let limit = spec.limit, limit > 0 { find["limit"] = .integer(limit) }
        if let collation = spec.collation { find["collation"] = .document(collation) }
        if let allowDiskUse = spec.allowDiskUse { find["allowDiskUse"] = .bool(allowDiskUse) }
        find["maxTimeMS"] = .integer(spec.maxTimeMS ?? defaultFindMaxTimeMS)
        return [
            "explain": .document(find),
            "verbosity": .string(verbosity.rawValue),
            "comment": .string(spec.comment ?? defaultComment),
        ]
    }

    public static func ping() -> BSONDocument {
        ["ping": .int32(1), "maxTimeMS": .integer(metadataMaxTimeMS), "comment": .string(defaultComment)]
    }

    public static func buildInfo() -> BSONDocument {
        ["buildInfo": .int32(1), "maxTimeMS": .integer(metadataMaxTimeMS), "comment": .string(defaultComment)]
    }

    // MARK: Handshake

    /// The first command on every connection: `hello`, or with `legacy` the older `isMaster`, which
    /// servers before 4.4.2 need (they answer `hello` with CommandNotFound). It describes the
    /// client, including the app name that shows up in the server's logs and `currentOp`. Like the
    /// handshake spec's, it carries no `comment` or `maxTimeMS`: the connect timeout bounds it.
    /// - Parameters:
    ///   - mechanismsOf: the user whose SASL mechanisms to ask for, with the database it
    ///     authenticates against, so automatic authentication can pick SCRAM-SHA-256 when it's offered.
    ///   - loadBalanced: the server is reached through a load balancer.
    public static func hello(
        legacy: Bool = false,
        client: BSONDocument,
        mechanismsOf user: (database: String, username: String)? = nil,
        loadBalanced: Bool = false
    ) -> BSONDocument {
        var command: BSONDocument = [legacy ? "isMaster" : "hello": .int32(1), "helloOk": .bool(true)]
        command.append("client", .document(client))
        if loadBalanced { command.append("loadBalanced", .bool(true)) }
        if let user {
            command.append("saslSupportedMechs", .string("\(user.database).\(user.username)"))
        }
        return command
    }

    /// The application name the server shows may be at most 128 bytes.
    public static let maxAppNameBytes = 128

    /// The `client` document of the handshake: the app's name, the driver, and the Mac it runs on.
    /// - Parameters:
    ///   - appName: nil or empty means the default the editor shows as its placeholder; a longer
    ///     name than the server keeps is shortened at a character boundary.
    ///   - driverVersion: the app's version, such as "1.2.0".
    public static func clientMetadata(appName: String?, driverVersion: String) -> BSONDocument {
        let name = appName.flatMap { $0.isEmpty ? nil : $0 } ?? ConnectionProfile.defaultAppName
        var client = BSONDocument()
        client.append("application", .document(["name": .string(truncated(name, toBytes: maxAppNameBytes))]))
        client.append("driver", .document(["name": .string("PuggleDB"), "version": .string(driverVersion)]))
        let version = ProcessInfo.processInfo.operatingSystemVersion
        client.append("os", .document([
            "type": .string("Darwin"),
            "name": .string("macOS"),
            "architecture": .string(machineArchitecture),
            "version": .string("\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"),
        ]))
        client.append("platform", .string("Swift"))
        return client
    }

    private static var machineArchitecture: String {
        #if arch(arm64)
        "arm64"
        #elseif arch(x86_64)
        "x86_64"
        #else
        "unknown"
        #endif
    }

    /// The longest prefix of `text` that fits in `limit` UTF-8 bytes without splitting a character.
    static func truncated(_ text: String, toBytes limit: Int) -> String {
        guard text.utf8.count > limit else { return text }
        var result = ""
        var size = 0
        for character in text {
            let length = character.utf8.count
            guard size + length <= limit else { break }
            result.append(character)
            size += length
        }
        return result
    }

    // MARK: Authentication

    /// Starts a SASL conversation (SCRAM or PLAIN) with the client's first message.
    /// `skipEmptyExchange` lets servers since 4.4 finish without an extra empty round.
    public static func saslStart(mechanism: String, payload: [UInt8]) -> BSONDocument {
        [
            "saslStart": .int32(1),
            "mechanism": .string(mechanism),
            "payload": .binary(BSONBinary(subtype: 0, data: Data(payload))),
            "autoAuthorize": .int32(1),
            "options": .document(["skipEmptyExchange": .bool(true)]),
        ]
    }

    /// The next message of a SASL conversation.
    public static func saslContinue(conversationID: BSONValue, payload: [UInt8]) -> BSONDocument {
        [
            "saslContinue": .int32(1),
            "conversationId": conversationID,
            "payload": .binary(BSONBinary(subtype: 0, data: Data(payload))),
        ]
    }

    /// MONGODB-X509: the server takes the user from the TLS client certificate. Servers since 3.4
    /// work out the user name themselves, so it's sent only when the profile names one.
    public static func authenticateX509(username: String?) -> BSONDocument {
        var command: BSONDocument = ["authenticate": .int32(1), "mechanism": .string("MONGODB-X509")]
        if let username, !username.isEmpty { command.append("user", .string(username)) }
        return command
    }
}
