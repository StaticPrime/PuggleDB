import Foundation

/// Reading and editing time series keys in one logical database: what `TS.INFO` says, samples in ranges (filtered,
/// counted and aggregated into buckets), adding and deleting samples, changing settings and labels, and compaction
/// rules. Its static functions read range replies into series for the Workbench’s charts. Options the server’s time
/// series module is too old for are refused before anything is sent (when its version is known), and a server without
/// time series throws `RedisTimeSeriesError.unavailable`.
///
/// Two things Redis 8.12’s time series does across logical databases are worth knowing: its label index (what
/// `TS.MRANGE`, `TS.MGET` and `TS.QUERYINDEX` search) is shared by every database, so those commands can list keys of
/// other databases, and a `FLUSHDB` in any database empties it; and replacing a sample in a database other than 0 drops
/// the series’ compaction rules.
public struct RedisTimeSeries: Sendable {
    /// The session commands go through.
    public let session: any RedisSession
    /// The logical database the keys are in.
    public let database: Int

    /// Works with time series keys in `database`, through `session`.
    public init(session: any RedisSession, database: Int) {
        self.session = session
        self.database = database
    }

    // MARK: Reading

    /// What the server says about the series (`TS.INFO`).
    public func info(of key: RedisKey) async throws -> RedisTimeSeriesInfo {
        try Self.info(from: try await send(RedisCommand("TS.INFO", RedisArgument(key.bytes))))
    }

    /// Samples in a range (`TS.RANGE`, or `TS.REVRANGE` newest first), filtered, counted and bucketed as the query asks.
    public func samples(of key: RedisKey, _ query: RedisTimeSeriesQuery = RedisTimeSeriesQuery()) async throws -> [RedisTimeSeriesSample] {
        try Self.samples(fromRangeReply: try await send(try rangeCommand(key, query)))
    }

    /// The last sample (`TS.GET`); nil when the series is empty.
    public func latestSample(of key: RedisKey) async throws -> RedisTimeSeriesSample? {
        try Self.sample(fromGetReply: try await send(RedisCommand("TS.GET", RedisArgument(key.bytes))))
    }

    /// `TS.RANGE key from to [LATEST] [FILTER_BY_TS …] [FILTER_BY_VALUE min max] [COUNT n] [[ALIGN a] AGGREGATION type
    /// bucket [BUCKETTIMESTAMP t] [EMPTY]]`, after checking the query.
    func rangeCommand(_ key: RedisKey, _ query: RedisTimeSeriesQuery) throws -> RedisCommand {
        if case .milliseconds(let from) = query.from, case .milliseconds(let to) = query.to, from > to {
            throw RedisTimeSeriesError.invalidQuery("The range’s start is after its end.")
        }
        var arguments: [RedisArgument] = [RedisArgument(key.bytes), RedisArgument(query.from.description), RedisArgument(query.to.description)]
        if query.includesLatestBucket {
            try requireModule(RedisVersion(1, 8), for: "Including a compaction’s open bucket")
            arguments.append("LATEST")
        }
        if !query.timestamps.isEmpty { arguments += ["FILTER_BY_TS"] + query.timestamps.map { RedisArgument($0) } }
        if let values = query.values { arguments += ["FILTER_BY_VALUE", RedisArgument(values.lowerBound), RedisArgument(values.upperBound)] }
        if let count = query.count { arguments += ["COUNT", RedisArgument(count)] }
        if let bucketing = query.bucketing {
            guard bucketing.bucketMilliseconds > 0 else { throw RedisTimeSeriesError.invalidQuery("A bucket must be at least 1 millisecond long.") }
            if bucketing.aggregation == .timeWeightedAverage { try requireModule(RedisVersion(1, 8), for: "The time-weighted average") }
            if let alignment = bucketing.alignment { arguments += ["ALIGN", RedisArgument(alignment.description)] }
            arguments += ["AGGREGATION", RedisArgument(bucketing.aggregation.rawValue), RedisArgument(bucketing.bucketMilliseconds)]
            if let timestamp = bucketing.bucketTimestamp {
                try requireModule(RedisVersion(1, 8), for: "Choosing each bucket’s timestamp")
                arguments += ["BUCKETTIMESTAMP", RedisArgument(timestamp.rawValue)]
            }
            if bucketing.includesEmptyBuckets {
                try requireModule(RedisVersion(1, 8), for: "Reporting empty buckets")
                arguments.append("EMPTY")
            }
        }
        return RedisCommand(query.newestFirst ? "TS.REVRANGE" : "TS.RANGE", arguments: arguments)
    }

    // MARK: Editing

    /// Adds a sample (`TS.ADD key timestamp value [ON_DUPLICATE policy]`) and returns its timestamp. On a key that
    /// doesn’t exist this makes a series with the server’s defaults. On Redis 8.12, a sample that replaces another in a
    /// database other than 0 drops the series’ compaction rules (`info(of:)` shows what’s left).
    @discardableResult
    public func add(to key: RedisKey, at timestamp: RedisTimeSeriesTimestamp = .now, value: Double,
                    onDuplicate: RedisTimeSeriesDuplicatePolicy? = nil) async throws -> Int64 {
        var arguments: [RedisArgument] = [RedisArgument(key.bytes)]
        switch timestamp {
        case .now: arguments.append("*")
        case .milliseconds(let milliseconds): arguments.append(RedisArgument(milliseconds))
        }
        arguments.append(RedisArgument(value))
        if let onDuplicate { arguments += ["ON_DUPLICATE", RedisArgument(onDuplicate.rawValue.uppercased())] }
        return try RedisModuleKeyReply.required(try await send(RedisCommand("TS.ADD", arguments: arguments)).int, "timestamp")
    }

    /// Deletes the samples from `start` to `end`, both included (`TS.DEL`), and returns how many went. The series stays,
    /// even when it’s left empty.
    @discardableResult
    public func delete(from key: RedisKey, between start: Int64, and end: Int64) async throws -> Int {
        guard start <= end else { throw RedisTimeSeriesError.invalidQuery("The range’s start is after its end.") }
        let reply = try await send(RedisCommand("TS.DEL", RedisArgument(key.bytes), RedisArgument(start), RedisArgument(end)))
        return RedisModuleKeyReply.int(reply) ?? 0
    }

    /// Changes a series’ settings (`TS.ALTER`): only those given change, and labels given replace all of them (an empty
    /// list removes them). The encoding can’t change.
    public func alter(_ key: RedisKey, _ settings: RedisTimeSeriesSettings) async throws {
        let arguments = Self.settingArguments(settings, creating: false)
        guard !arguments.isEmpty else { return }
        _ = try await send(RedisCommand("TS.ALTER", arguments: [RedisArgument(key.bytes)] + arguments))
    }

    /// Adds a compaction rule (`TS.CREATERULE source destination AGGREGATION type bucket [alignment]`): samples added
    /// to `source` from now on are aggregated into `destination`, which must exist already and have no rules of its own.
    public func createRule(from source: RedisKey, to destination: RedisKey, _ aggregation: RedisTimeSeriesAggregation, bucketMilliseconds: Int64,
                           alignment: Int64? = nil) async throws {
        guard bucketMilliseconds > 0 else { throw RedisTimeSeriesError.invalidQuery("A bucket must be at least 1 millisecond long.") }
        if aggregation == .timeWeightedAverage { try requireModule(RedisVersion(1, 8), for: "The time-weighted average") }
        var arguments: [RedisArgument] = [RedisArgument(source.bytes), RedisArgument(destination.bytes), "AGGREGATION",
                                          RedisArgument(aggregation.rawValue), RedisArgument(bucketMilliseconds)]
        if let alignment {
            try requireModule(RedisVersion(1, 8), for: "Aligning a rule’s buckets")
            arguments.append(RedisArgument(alignment))
        }
        _ = try await send(RedisCommand("TS.CREATERULE", arguments: arguments))
    }

    /// Removes a compaction rule (`TS.DELETERULE`); the destination keeps the samples it has.
    public func deleteRule(from source: RedisKey, to destination: RedisKey) async throws {
        _ = try await send(RedisCommand("TS.DELETERULE", RedisArgument(source.bytes), RedisArgument(destination.bytes)))
    }

    /// Makes an empty series (`TS.CREATE key [RETENTION] [ENCODING] [CHUNK_SIZE] [DUPLICATE_POLICY] [LABELS …]`),
    /// refusing a name that’s taken (`EXISTS` first), then sets the time to live (`EXPIRE`). A failed `EXPIRE` is
    /// reported in the result, since the key was made either way.
    public func create(_ key: RedisKey, settings: RedisTimeSeriesSettings = RedisTimeSeriesSettings(), ttl: Int? = nil) async throws -> RedisTimeSeriesCreation {
        if let problem = RedisModuleKeyWrites.ttlProblem(ttl) { throw RedisTimeSeriesError.invalidTTL(problem) }
        if try await RedisModuleKeyWrites.exists(key, session: session, database: database) { throw RedisTimeSeriesError.keyExists(key) }
        _ = try await send(RedisCommand("TS.CREATE", arguments: [RedisArgument(key.bytes)] + Self.settingArguments(settings, creating: true)))
        return RedisTimeSeriesCreation(expiryError: await RedisModuleKeyWrites.applyTTL(ttl, to: key, session: session, database: database))
    }

    static func settingArguments(_ settings: RedisTimeSeriesSettings, creating: Bool) -> [RedisArgument] {
        var arguments: [RedisArgument] = []
        if let retention = settings.retentionMilliseconds { arguments += ["RETENTION", RedisArgument(retention)] }
        if creating, let encoding = settings.encoding { arguments += ["ENCODING", RedisArgument(encoding.rawValue.uppercased())] }
        if let chunkSize = settings.chunkSize { arguments += ["CHUNK_SIZE", RedisArgument(chunkSize)] }
        if let policy = settings.duplicatePolicy { arguments += ["DUPLICATE_POLICY", RedisArgument(policy.rawValue.uppercased())] }
        if let labels = settings.labels {
            arguments.append("LABELS")
            for label in labels { arguments += [RedisArgument(label.name), RedisArgument(label.value ?? "")] }
        }
        return arguments
    }

    // MARK: Replies for charts

    /// The samples of a `TS.RANGE` or `TS.REVRANGE` reply: `[[timestamp, value], …]`, values as strings in RESP2 and
    /// doubles in RESP3.
    public static func samples(fromRangeReply reply: RedisValue) throws -> [RedisTimeSeriesSample] {
        if let error = reply.error { throw error }
        if reply.isNull { return [] }
        guard let items = reply.elements else { throw RedisModuleKeyReply.invalid("samples") }
        return try items.map(sample(from:))
    }

    /// The series of a `TS.MRANGE` or `TS.MREVRANGE` reply, `WITHLABELS`, `SELECTED_LABELS` and `GROUPBY … REDUCE`
    /// included: in RESP2 a list of `[key, labels, samples]`, in RESP3 a map from each key to `[labels, details…,
    /// samples]`. A group’s reducers and sources, which RESP2 lists as the labels `__reducer__` and `__source__`, come
    /// out of the labels.
    public static func series(fromMultiRangeReply reply: RedisValue) throws -> [RedisTimeSeriesSeries] {
        if let error = reply.error { throw error }
        if case .map(let pairs) = reply {
            return try pairs.map { pair in
                guard let parts = pair.value.elements, let last = parts.last else { throw RedisModuleKeyReply.invalid("series") }
                var series = RedisTimeSeriesSeries(name: try RedisModuleKeyReply.required(pair.key.data, "series name"))
                if parts.count > 1 { series.labels = labels(from: parts[0]) }
                for detail in parts.dropFirst().dropLast() {
                    for entry in detail.pairs ?? [] {
                        let values = entry.value.elements ?? [entry.value]
                        switch entry.key.string?.lowercased() {
                        case "reducers": series.reducers += values.compactMap(\.string)
                        case "sources": series.sources += values.compactMap(\.data)
                        case "aggregators": series.aggregators += values.compactMap(\.string)
                        default: break
                        }
                    }
                }
                series.samples = try samples(fromRangeReply: last)
                return separatingGroupLabels(series)
            }
        }
        if reply.isNull { return [] }
        guard let items = reply.elements else { throw RedisModuleKeyReply.invalid("series") }
        return try items.map { item in
            guard let parts = item.elements, parts.count >= 2, let last = parts.last else { throw RedisModuleKeyReply.invalid("series") }
            var series = RedisTimeSeriesSeries(name: try RedisModuleKeyReply.required(parts[0].data, "series name"))
            if parts.count > 2 { series.labels = labels(from: parts[1]) }
            series.samples = try samples(fromRangeReply: last)
            return separatingGroupLabels(series)
        }
    }

    /// The series to chart for a command and its reply: one named after the key for `TS.RANGE` and `TS.REVRANGE`, one
    /// per key or group for `TS.MRANGE` and `TS.MREVRANGE`; nil for any other command, or a reply that isn’t one of
    /// those.
    public static func chartSeries(for command: RedisCommand, reply: RedisValue) -> [RedisTimeSeriesSeries]? {
        switch command.name {
        case "TS.RANGE", "TS.REVRANGE":
            guard command.arguments.count > 1, let samples = try? samples(fromRangeReply: reply) else { return nil }
            return [RedisTimeSeriesSeries(name: command.arguments[1], samples: samples)]
        case "TS.MRANGE", "TS.MREVRANGE":
            return try? series(fromMultiRangeReply: reply)
        default:
            return nil
        }
    }

    /// A `TS.GET` reply: `[timestamp, value]`, or an empty list for an empty series.
    public static func sample(fromGetReply reply: RedisValue) throws -> RedisTimeSeriesSample? {
        if let error = reply.error { throw error }
        guard let parts = reply.elements, !parts.isEmpty else { return nil }
        return try sample(from: reply)
    }

    static func sample(from value: RedisValue) throws -> RedisTimeSeriesSample {
        guard let parts = value.elements, parts.count == 2 else { throw RedisModuleKeyReply.invalid("sample") }
        let timestamp = try RedisModuleKeyReply.required(parts[0].int, "timestamp")
        let number = try RedisModuleKeyReply.required(parts[1].double, "value")
        return RedisTimeSeriesSample(timestamp: timestamp, value: number, text: RedisModuleKeyReply.numberText(parts[1]))
    }

    /// Labels: a map in RESP3, a list of `[name, value]` in RESP2.
    static func labels(from value: RedisValue) -> [RedisTimeSeriesLabel] {
        if case .map(let pairs) = value {
            return pairs.compactMap { pair in pair.key.string.map { RedisTimeSeriesLabel(name: $0, value: pair.value.string) } }
        }
        return (value.elements ?? []).compactMap { item in
            guard let pair = item.elements, pair.count == 2, let name = pair[0].string else { return nil }
            return RedisTimeSeriesLabel(name: name, value: pair[1].string)
        }
    }

    /// Moves RESP2’s `__reducer__` and `__source__` labels into the series’ reducers and sources.
    private static func separatingGroupLabels(_ series: RedisTimeSeriesSeries) -> RedisTimeSeriesSeries {
        var series = series
        var kept: [RedisTimeSeriesLabel] = []
        for label in series.labels {
            switch label.name {
            case "__reducer__": series.reducers += [label.value ?? ""]
            case "__source__": series.sources += (label.value ?? "").split(separator: ",").map { Data($0.utf8) }
            default: kept.append(label)
            }
        }
        series.labels = kept
        return series
    }

    // MARK: TS.INFO

    static func info(from reply: RedisValue) throws -> RedisTimeSeriesInfo {
        guard let pairs = reply.pairs else { throw RedisModuleKeyReply.invalid("time series info") }
        func field(_ name: String) -> RedisValue? { pairs.first { $0.key.string == name }?.value }
        var rules: [RedisTimeSeriesRule] = []
        if let value = field("rules") {
            if case .map(let entries) = value {
                for entry in entries {
                    guard let destination = entry.key.data, let parts = entry.value.elements, parts.count >= 2,
                          let bucket = parts[0].int, let name = parts[1].string else { continue }
                    rules.append(RedisTimeSeriesRule(destination: RedisKey(destination), bucketMilliseconds: bucket, aggregationName: name,
                                                     alignment: parts.count > 2 ? parts[2].int : nil))
                }
            } else {
                for item in value.elements ?? [] {
                    guard let parts = item.elements, parts.count >= 3, let destination = parts[0].data, let bucket = parts[1].int,
                          let name = parts[2].string else { continue }
                    rules.append(RedisTimeSeriesRule(destination: RedisKey(destination), bucketMilliseconds: bucket, aggregationName: name,
                                                     alignment: parts.count > 3 ? parts[3].int : nil))
                }
            }
        }
        return RedisTimeSeriesInfo(
            totalSamples: field("totalSamples")?.int ?? 0,
            memoryUsage: field("memoryUsage")?.int,
            firstTimestamp: field("firstTimestamp")?.int ?? 0,
            lastTimestamp: field("lastTimestamp")?.int ?? 0,
            retentionMilliseconds: field("retentionTime")?.int ?? 0,
            chunkCount: field("chunkCount")?.int,
            chunkSize: field("chunkSize")?.int,
            chunkType: field("chunkType")?.string,
            duplicatePolicy: field("duplicatePolicy")?.string.flatMap(RedisTimeSeriesDuplicatePolicy.init(name:)),
            labels: field("labels").map(labels(from:)) ?? [],
            sourceKey: field("sourceKey")?.data.map(RedisKey.init),
            rules: rules,
            ignoreMaxTimeDifference: field("ignoreMaxTimeDiff")?.int,
            ignoreMaxValueDifference: field("ignoreMaxValDiff")?.double,
            fields: pairs
        )
    }

    // MARK: Sending

    /// The server’s time series module version, when it’s known.
    var moduleVersion: RedisVersion? {
        session.server.modules.first { $0.name.lowercased() == "timeseries" }?.version
    }

    private func requireModule(_ version: RedisVersion, for feature: String) throws {
        if let moduleVersion, moduleVersion < version {
            throw RedisTimeSeriesError.needsNewerModule(feature: feature, version: version, moduleVersion: moduleVersion)
        }
    }

    /// Sends a command, turning “unknown command” into `RedisTimeSeriesError.unavailable`.
    private func send(_ command: RedisCommand) async throws -> RedisValue {
        do {
            return try await session.send(command, database: database)
        } catch where RedisModuleKeyReply.isUnknownCommand(error) {
            throw RedisTimeSeriesError.unavailable
        }
    }
}
