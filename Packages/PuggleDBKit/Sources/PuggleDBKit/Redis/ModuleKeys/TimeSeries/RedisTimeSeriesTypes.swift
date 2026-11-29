import Foundation

// MARK: Samples and series

/// One sample: when, in milliseconds since 1970, and its value, as a number and as the text the server wrote.
public struct RedisTimeSeriesSample: Hashable, Sendable {
    /// When it was taken, in milliseconds since 1970.
    public var timestamp: Int64
    /// The value (NaN for a sample stored as NaN, or an empty bucket some aggregations fill).
    public var value: Double
    /// The value as the server wrote it (`2.25`, `NaN`).
    public var text: String

    /// A sample; its text is the value written out when none is given.
    public init(timestamp: Int64, value: Double, text: String? = nil) {
        self.timestamp = timestamp
        self.value = value
        self.text = text ?? RedisArgument.text(value)
    }

    /// When it was taken.
    public var date: Date { Date(timeIntervalSince1970: Double(timestamp) / 1000) }
}

/// A label on a series: a name and its value. A value is nil in a reply that asked for a label the series doesn’t
/// have (`SELECTED_LABELS`).
public struct RedisTimeSeriesLabel: Hashable, Sendable {
    /// The label’s name.
    public var name: String
    /// The label’s value; nil when the series doesn’t have the label.
    public var value: String?

    /// A label from its name and value.
    public init(name: String, value: String?) {
        self.name = name
        self.value = value
    }
}

/// One series of a range reply, for charting: a key’s samples, or, with `GROUPBY`, a group’s.
public struct RedisTimeSeriesSeries: Hashable, Sendable, Identifiable {
    /// The key, or the group (`room=kitchen`).
    public var name: Data
    /// The labels the reply included (none without `WITHLABELS` or `SELECTED_LABELS`).
    public var labels: [RedisTimeSeriesLabel]
    /// The samples, in the reply’s order.
    public var samples: [RedisTimeSeriesSample]
    /// The reducers that made a group (`GROUPBY … REDUCE max`).
    public var reducers: [String]
    /// The keys a group was made from.
    public var sources: [Data]
    /// The aggregations applied, as RESP3 replies list them.
    public var aggregators: [String]

    /// The name, which identifies the series in a chart.
    public var id: Data { name }

    /// A series from its parts.
    public init(name: Data, labels: [RedisTimeSeriesLabel] = [], samples: [RedisTimeSeriesSample] = [], reducers: [String] = [], sources: [Data] = [],
                aggregators: [String] = []) {
        self.name = name
        self.labels = labels
        self.samples = samples
        self.reducers = reducers
        self.sources = sources
        self.aggregators = aggregators
    }

    /// The name as text, for a legend.
    public var displayName: String { RedisKey(name).text }
}

// MARK: Options

/// How samples in a bucket are combined (`AGGREGATION`, `TS.CREATERULE`).
public enum RedisTimeSeriesAggregation: String, Hashable, Sendable, CaseIterable {
    /// The mean.
    case average = "avg"
    /// The first sample’s value.
    case first
    /// The last sample’s value.
    case last
    /// The smallest value.
    case minimum = "min"
    /// The largest value.
    case maximum = "max"
    /// The sum.
    case sum
    /// The difference between the largest and smallest values.
    case range
    /// How many samples.
    case count
    /// The population standard deviation.
    case populationStandardDeviation = "std.p"
    /// The sample standard deviation.
    case sampleStandardDeviation = "std.s"
    /// The population variance.
    case populationVariance = "var.p"
    /// The sample variance.
    case sampleVariance = "var.s"
    /// The time-weighted average (time series 1.8 and later).
    case timeWeightedAverage = "twa"

    /// Reads a name in any case, as `TS.INFO` writes it (`AVG`, `STD.P`).
    public init?(name: String) {
        self.init(rawValue: name.lowercased())
    }
}

/// What happens when a sample is added at a timestamp that already has one.
public enum RedisTimeSeriesDuplicatePolicy: String, Hashable, Sendable, CaseIterable {
    /// The sample is refused.
    case block
    /// The old sample stays.
    case first
    /// The new sample replaces it.
    case last
    /// The smaller value stays.
    case minimum = "min"
    /// The larger value stays.
    case maximum = "max"
    /// The two are added.
    case sum

    /// Reads a policy in any case, as `TS.INFO` writes it (`block`).
    public init?(name: String) {
        self.init(rawValue: name.lowercased())
    }
}

/// How a series’ chunks are stored.
public enum RedisTimeSeriesEncoding: String, Hashable, Sendable, CaseIterable {
    /// Compressed chunks, the default: much smaller.
    case compressed
    /// Uncompressed chunks.
    case uncompressed
}

/// When a new sample is taken.
public enum RedisTimeSeriesTimestamp: Hashable, Sendable {
    /// `*`: the server’s clock.
    case now
    /// A time, in milliseconds since 1970.
    case milliseconds(Int64)
}

/// One end of a range of samples.
public enum RedisTimeSeriesBound: Hashable, Sendable, CustomStringConvertible {
    /// `-`: the first sample.
    case earliest
    /// `+`: the last sample.
    case latest
    /// A time, in milliseconds since 1970.
    case milliseconds(Int64)

    /// The argument the range commands take.
    public var description: String {
        switch self {
        case .earliest: "-"
        case .latest: "+"
        case .milliseconds(let milliseconds): String(milliseconds)
        }
    }
}

/// Where buckets start (`ALIGN`).
public enum RedisTimeSeriesAlignment: Hashable, Sendable, CustomStringConvertible {
    /// At the range’s start.
    case start
    /// At the range’s end.
    case end
    /// At a timestamp.
    case milliseconds(Int64)

    /// The argument `ALIGN` takes.
    public var description: String {
        switch self {
        case .start: "start"
        case .end: "end"
        case .milliseconds(let milliseconds): String(milliseconds)
        }
    }
}

/// Which timestamp each bucket’s sample gets (`BUCKETTIMESTAMP`, time series 1.8 and later).
public enum RedisTimeSeriesBucketTimestamp: String, Hashable, Sendable, CaseIterable {
    /// The bucket’s start.
    case start
    /// The bucket’s end.
    case end
    /// The bucket’s middle.
    case middle = "mid"
}

/// Samples combined into buckets.
public struct RedisTimeSeriesBucketing: Hashable, Sendable {
    /// How a bucket’s samples are combined.
    public var aggregation: RedisTimeSeriesAggregation
    /// How long a bucket is, in milliseconds.
    public var bucketMilliseconds: Int64
    /// Where buckets start; nil for 0 (the epoch).
    public var alignment: RedisTimeSeriesAlignment?
    /// Which timestamp each bucket’s sample gets; nil for its start.
    public var bucketTimestamp: RedisTimeSeriesBucketTimestamp?
    /// `EMPTY`: report empty buckets too (time series 1.8 and later).
    public var includesEmptyBuckets: Bool

    /// Buckets of a length combined by an aggregation.
    public init(_ aggregation: RedisTimeSeriesAggregation, bucketMilliseconds: Int64, alignment: RedisTimeSeriesAlignment? = nil,
                bucketTimestamp: RedisTimeSeriesBucketTimestamp? = nil, includesEmptyBuckets: Bool = false) {
        self.aggregation = aggregation
        self.bucketMilliseconds = bucketMilliseconds
        self.alignment = alignment
        self.bucketTimestamp = bucketTimestamp
        self.includesEmptyBuckets = includesEmptyBuckets
    }
}

/// Which samples `TS.RANGE` and `TS.REVRANGE` read, and how.
public struct RedisTimeSeriesQuery: Hashable, Sendable {
    /// Where the range starts (included).
    public var from: RedisTimeSeriesBound
    /// Where the range ends (included).
    public var to: RedisTimeSeriesBound
    /// Newest first (`TS.REVRANGE`).
    public var newestFirst: Bool
    /// `LATEST`: include a compaction’s bucket that’s still open (time series 1.8 and later).
    public var includesLatestBucket: Bool
    /// `FILTER_BY_TS`: only samples at these timestamps.
    public var timestamps: [Int64]
    /// `FILTER_BY_VALUE`: only samples with values in this range.
    public var values: ClosedRange<Double>?
    /// `COUNT`: at most this many samples (or buckets).
    public var count: Int?
    /// How samples are combined into buckets; nil for raw samples.
    public var bucketing: RedisTimeSeriesBucketing?

    /// A query: by default, every sample, oldest first.
    public init(from: RedisTimeSeriesBound = .earliest, to: RedisTimeSeriesBound = .latest, newestFirst: Bool = false, includesLatestBucket: Bool = false,
                timestamps: [Int64] = [], values: ClosedRange<Double>? = nil, count: Int? = nil, bucketing: RedisTimeSeriesBucketing? = nil) {
        self.from = from
        self.to = to
        self.newestFirst = newestFirst
        self.includesLatestBucket = includesLatestBucket
        self.timestamps = timestamps
        self.values = values
        self.count = count
        self.bucketing = bucketing
    }
}

/// How a new series is set up (`TS.CREATE`), or what changes on one (`TS.ALTER`, where nil leaves a setting alone).
public struct RedisTimeSeriesSettings: Hashable, Sendable {
    /// How long samples are kept, in milliseconds; 0 keeps them for ever.
    public var retentionMilliseconds: Int64?
    /// Only when making a series.
    public var encoding: RedisTimeSeriesEncoding?
    /// Bytes per chunk (a multiple of 8, from 48 to 1,048,576).
    public var chunkSize: Int?
    /// What happens to a sample at a timestamp that has one.
    public var duplicatePolicy: RedisTimeSeriesDuplicatePolicy?
    /// The labels; when altering, these replace every label, and an empty list removes them all.
    public var labels: [RedisTimeSeriesLabel]?

    /// Settings: by default, the server’s for a new series, and no change for an existing one.
    public init(retentionMilliseconds: Int64? = nil, encoding: RedisTimeSeriesEncoding? = nil, chunkSize: Int? = nil,
                duplicatePolicy: RedisTimeSeriesDuplicatePolicy? = nil, labels: [RedisTimeSeriesLabel]? = nil) {
        self.retentionMilliseconds = retentionMilliseconds
        self.encoding = encoding
        self.chunkSize = chunkSize
        self.duplicatePolicy = duplicatePolicy
        self.labels = labels
    }
}

// MARK: Information

/// A compaction rule: samples of this series aggregated into another.
public struct RedisTimeSeriesRule: Hashable, Sendable {
    /// The series the aggregated samples go to.
    public var destination: RedisKey
    /// How long a bucket is, in milliseconds.
    public var bucketMilliseconds: Int64
    /// The aggregation as the server names it (`AVG`), and as a case when PuggleDB knows it.
    public var aggregationName: String
    /// The aggregation as a case; nil for one PuggleDB doesn’t know.
    public var aggregation: RedisTimeSeriesAggregation?
    /// Where buckets start (time series 1.8 and later); nil before.
    public var alignment: Int64?

    /// A rule from its parts.
    public init(destination: RedisKey, bucketMilliseconds: Int64, aggregationName: String, alignment: Int64? = nil) {
        self.destination = destination
        self.bucketMilliseconds = bucketMilliseconds
        self.aggregationName = aggregationName
        aggregation = RedisTimeSeriesAggregation(name: aggregationName)
        self.alignment = alignment
    }
}

/// What `TS.INFO` says about a series. Fields that newer versions added are nil on older ones.
public struct RedisTimeSeriesInfo: Hashable, Sendable {
    /// How many samples it has.
    public var totalSamples: Int64
    /// Bytes.
    public var memoryUsage: Int64?
    /// The first and last samples’ timestamps (0 when the series is empty).
    public var firstTimestamp: Int64
    /// The last sample’s timestamp (0 when the series is empty).
    public var lastTimestamp: Int64
    /// Milliseconds samples are kept; 0 keeps them for ever.
    public var retentionMilliseconds: Int64
    /// How many chunks its samples take.
    public var chunkCount: Int64?
    /// Bytes per chunk.
    public var chunkSize: Int64?
    /// `compressed` or `uncompressed`.
    public var chunkType: String?
    /// Nil when the series has none of its own (it then follows the server’s setting).
    public var duplicatePolicy: RedisTimeSeriesDuplicatePolicy?
    /// Its labels.
    public var labels: [RedisTimeSeriesLabel]
    /// The series this one is a compaction of.
    public var sourceKey: RedisKey?
    /// Its compaction rules.
    public var rules: [RedisTimeSeriesRule]
    /// Samples closer in time than this to the last one are ignored when their value is also close (time series 1.12
    /// and later).
    public var ignoreMaxTimeDifference: Int64?
    /// Samples closer in value than this to the last one, and close in time, are ignored.
    public var ignoreMaxValueDifference: Double?
    /// Every field the server sent, in its order.
    public var fields: [RedisPair]

    /// Information from its parts.
    public init(totalSamples: Int64 = 0, memoryUsage: Int64? = nil, firstTimestamp: Int64 = 0, lastTimestamp: Int64 = 0, retentionMilliseconds: Int64 = 0,
                chunkCount: Int64? = nil, chunkSize: Int64? = nil, chunkType: String? = nil, duplicatePolicy: RedisTimeSeriesDuplicatePolicy? = nil,
                labels: [RedisTimeSeriesLabel] = [], sourceKey: RedisKey? = nil, rules: [RedisTimeSeriesRule] = [], ignoreMaxTimeDifference: Int64? = nil,
                ignoreMaxValueDifference: Double? = nil, fields: [RedisPair] = []) {
        self.totalSamples = totalSamples
        self.memoryUsage = memoryUsage
        self.firstTimestamp = firstTimestamp
        self.lastTimestamp = lastTimestamp
        self.retentionMilliseconds = retentionMilliseconds
        self.chunkCount = chunkCount
        self.chunkSize = chunkSize
        self.chunkType = chunkType
        self.duplicatePolicy = duplicatePolicy
        self.labels = labels
        self.sourceKey = sourceKey
        self.rules = rules
        self.ignoreMaxTimeDifference = ignoreMaxTimeDifference
        self.ignoreMaxValueDifference = ignoreMaxValueDifference
        self.fields = fields
    }
}

/// What making a time series key did.
public struct RedisTimeSeriesCreation: Hashable, Sendable {
    /// Why the time to live couldn’t be set, when it couldn’t: the key was made without one.
    public var expiryError: RedisError?

    /// What making the key did.
    public init(expiryError: RedisError? = nil) {
        self.expiryError = expiryError
    }
}

// MARK: Errors

/// Why a time series call couldn’t go ahead.
public enum RedisTimeSeriesError: Error, Hashable, Sendable, LocalizedError {
    /// The server has no time series.
    case unavailable
    /// The key exists already, so it can’t be made.
    case keyExists(RedisKey)
    /// An option the server’s time series module is too old for.
    case needsNewerModule(feature: String, version: RedisVersion, moduleVersion: RedisVersion)
    /// `ALIGN` without `AGGREGATION`, a bucket of 0 or less, a range the wrong way round…
    case invalidQuery(String)
    /// The time to live isn’t one Redis takes.
    case invalidTTL(String)

    /// The reason as a sentence, with advice where there is some.
    public var errorDescription: String? {
        switch self {
        case .unavailable: "This server doesn’t have time series. They need Redis 8, or the time series module loaded on an older server."
        case .keyExists(let key): "The key “\(key.text)” exists already. Choose another name."
        case .needsNewerModule(let feature, let version, let moduleVersion):
            "\(feature) needs time series \(version.major).\(version.minor) or later, and this server has \(moduleVersion)."
        case .invalidQuery(let reason): reason
        case .invalidTTL(let reason): reason
        }
    }
}
