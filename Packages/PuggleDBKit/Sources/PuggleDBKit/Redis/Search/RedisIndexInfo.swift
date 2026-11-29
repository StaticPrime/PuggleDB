import Foundation

// MARK: FT.INFO

/// One figure from `FT.INFO`, as the server named and wrote it, with a readable title and its number when it has one.
public struct RedisIndexStatistic: Hashable, Sendable, Identifiable {
    /// The server’s name for it: `inverted_sz_mb`, `bytes_collected`, `dialect_2`.
    public var key: String
    /// What people call it: “Inverted index”, “Bytes collected”, “Dialect 2”.
    public var title: String
    /// The value as sent (`0.0322`, `nan`, `N/A`), or nested values written out.
    public var value: String
    /// The value as a number; nil for text, `nan` and lists.
    public var number: Double?

    public var id: String { key }

    public init(key: String, title: String? = nil, value: String, number: Double? = nil) {
        self.key = key
        self.title = title ?? RedisIndexStatistic.title(for: key)
        self.value = value
        self.number = number
    }

    init(key: String, reply: RedisValue) {
        let number = RedisSearchReplyReading.number(reply)
        self.init(key: key, value: RedisSearchReplyReading.display(reply), number: reply.elements == nil && reply.pairs == nil ? number : nil)
    }

    /// A readable title for a server name: known names have their own, others are written in words (`gc_blocks_denied`
    /// → “Gc blocks denied”).
    static func title(for key: String) -> String {
        if let known = titles[key] { return known }
        let words = key.replacingOccurrences(of: "_", with: " ")
        return words.prefix(1).uppercased() + words.dropFirst()
    }

    private static let titles: [String: String] = [
        "num_docs": "Documents", "max_doc_id": "Highest document ID", "num_terms": "Terms", "num_records": "Records",
        "inverted_sz_mb": "Inverted index", "vector_index_sz_mb": "Vector index", "total_inverted_index_blocks": "Inverted index blocks",
        "offset_vectors_sz_mb": "Offset vectors", "doc_table_size_mb": "Document table", "sortable_values_size_mb": "Sortable values",
        "key_table_size_mb": "Key table", "tag_overhead_sz_mb": "Tag overhead", "text_overhead_sz_mb": "Text overhead",
        "total_index_memory_sz_mb": "Total memory", "geoshapes_sz_mb": "Geo shapes", "records_per_doc_avg": "Records per document",
        "bytes_per_record_avg": "Bytes per record", "offsets_per_term_avg": "Offsets per term", "offset_bits_per_record_avg": "Offset bits per record",
        "hash_indexing_failures": "Indexing failures", "total_indexing_time": "Total indexing time (ms)", "indexing": "Indexing",
        "percent_indexed": "Indexed", "number_of_uses": "Uses", "number_of_admin_ops": "Administrative operations", "cleaning": "Cleaning",
        "bytes_collected": "Bytes collected", "total_ms_run": "Time run (ms)", "total_cycles": "Cycles", "average_cycle_time_ms": "Average cycle (ms)",
        "last_run_time_ms": "Last run (ms)", "gc_numeric_trees_missed": "Numeric trees missed", "gc_blocks_denied": "Blocks denied",
        "global_idle": "Idle cursors (all indexes)", "global_total": "Cursors (all indexes)", "index_capacity": "Cursor capacity",
        "index_total": "Cursors", "index_total_internal": "Internal cursors", "dialect_1": "Dialect 1", "dialect_2": "Dialect 2",
        "dialect_3": "Dialect 3", "dialect_4": "Dialect 4", "indexing failures": "Indexing failures", "last indexing error": "Last indexing error",
        "last indexing error key": "Key of the last indexing error", "background indexing status": "Background indexing",
        "memory": "Memory (bytes)", "marked_deleted": "Marked deleted", "direct_hnsw_insertions": "Direct HNSW insertions",
        "flat_buffer_size": "Flat buffer size",
    ]
}

/// Indexing errors, for an index as a whole or for one of its fields.
public struct RedisIndexErrors: Hashable, Sendable {
    /// How many documents couldn’t be indexed (a value that didn’t fit its field’s type, for example).
    public var failures: Int64
    /// The latest error’s text; nil when there was none.
    public var lastError: String?
    /// The key of the document behind the latest error.
    public var lastErrorKey: RedisKey?
    /// The background indexing’s state (`OK`, or why it stopped, such as running out of memory).
    public var backgroundStatus: String?

    public init(failures: Int64 = 0, lastError: String? = nil, lastErrorKey: RedisKey? = nil, backgroundStatus: String? = nil) {
        self.failures = failures
        self.lastError = lastError
        self.lastErrorKey = lastErrorKey
        self.backgroundStatus = backgroundStatus
    }

    init(_ reply: RedisValue?) {
        let pairs = RedisSearchReplyReading.pairs(reply) ?? []
        failures = RedisSearchReplyReading.integer(RedisSearchReplyReading.value("indexing failures", in: pairs)) ?? 0
        func meaningful(_ value: RedisValue?) -> RedisValue? {
            guard let value, let text = value.string, text != "N/A", !text.isEmpty else { return nil }
            return value
        }
        lastError = meaningful(RedisSearchReplyReading.value("last indexing error", in: pairs))?.string
        lastErrorKey = meaningful(RedisSearchReplyReading.value("last indexing error key", in: pairs))?.data.map(RedisKey.init)
        backgroundStatus = RedisSearchReplyReading.value("background indexing status", in: pairs)?.string
    }

    /// Whether anything went wrong.
    public var hasErrors: Bool { failures > 0 || lastError != nil || (backgroundStatus.map { $0 != "OK" } ?? false) }
}

/// One field’s statistics from `FT.INFO`’s “field statistics”.
public struct RedisIndexFieldStatistics: Hashable, Sendable, Identifiable {
    /// The hash field or JSON path.
    public var identifier: String
    /// The field’s name in queries.
    public var attribute: String
    /// The field’s indexing errors.
    public var errors: RedisIndexErrors
    /// Everything else reported for the field (a vector field’s memory, for example), in order.
    public var statistics: [RedisIndexStatistic]

    public var id: String { attribute }

    public init(identifier: String, attribute: String, errors: RedisIndexErrors = RedisIndexErrors(), statistics: [RedisIndexStatistic] = []) {
        self.identifier = identifier
        self.attribute = attribute
        self.errors = errors
        self.statistics = statistics
    }
}

/// Everything `FT.INFO` says about an index: its definition (what `FT.CREATE` would make it again), its counts, how
/// far indexing has got and what failed, its memory, and its garbage collection, cursor and dialect statistics.
/// Anything the server adds that has no property here is kept in `otherStatistics`, so nothing is hidden.
public struct RedisIndexInfo: Hashable, Sendable, Identifiable {
    /// The index’s name.
    public var name: String
    /// The index as `FT.CREATE` would make it again. `FT.INFO` doesn’t report some options (phonetic matching,
    /// LANGUAGE when it’s English, TEMPORARY, SKIPINITIALSCAN), so those are missing here.
    public var definition: RedisIndexDefinition
    /// `num_docs`.
    public var documentCount: Int64
    /// `max_doc_id`.
    public var maxDocumentID: Int64
    /// `num_terms`: distinct words in TEXT fields.
    public var termCount: Int64
    /// `num_records`: indexed field values.
    public var recordCount: Int64
    /// Whether it’s still indexing keys that existed when it was made.
    public var isIndexing: Bool
    /// How much of that is done, 0 to 1.
    public var percentIndexed: Double
    /// `hash_indexing_failures`: documents that couldn’t be indexed.
    public var indexingFailures: Int64
    /// `total_indexing_time`, in milliseconds.
    public var totalIndexingTime: Double?
    /// `number_of_uses`.
    public var useCount: Int64?
    /// Whether it’s being cleaned up after a drop.
    public var isCleaning: Bool
    /// The memory figures, in megabytes as the server reports them (`inverted_sz_mb`…), in its order.
    public var memory: [RedisIndexStatistic]
    /// `total_index_memory_sz_mb`, in megabytes.
    public var totalMemoryMegabytes: Double?
    /// The averages (`records_per_doc_avg`…).
    public var averages: [RedisIndexStatistic]
    /// “Index Errors”.
    public var errors: RedisIndexErrors
    /// “field statistics”: each field’s errors and figures.
    public var fieldStatistics: [RedisIndexFieldStatistics]
    /// `gc_stats`.
    public var garbageCollection: [RedisIndexStatistic]
    /// `cursor_stats`.
    public var cursors: [RedisIndexStatistic]
    /// `dialect_stats`: how often each query dialect was used.
    public var dialects: [RedisIndexStatistic]
    /// Everything else, in the server’s order.
    public var otherStatistics: [RedisIndexStatistic]

    public var id: String { name }

    /// The schema’s fields (the definition’s).
    public var fields: [RedisIndexField] { definition.fields }

    public init(name: String, definition: RedisIndexDefinition, documentCount: Int64 = 0, maxDocumentID: Int64 = 0, termCount: Int64 = 0,
                recordCount: Int64 = 0, isIndexing: Bool = false, percentIndexed: Double = 1, indexingFailures: Int64 = 0,
                totalIndexingTime: Double? = nil, useCount: Int64? = nil, isCleaning: Bool = false, memory: [RedisIndexStatistic] = [],
                totalMemoryMegabytes: Double? = nil, averages: [RedisIndexStatistic] = [], errors: RedisIndexErrors = RedisIndexErrors(),
                fieldStatistics: [RedisIndexFieldStatistics] = [], garbageCollection: [RedisIndexStatistic] = [], cursors: [RedisIndexStatistic] = [],
                dialects: [RedisIndexStatistic] = [], otherStatistics: [RedisIndexStatistic] = []) {
        self.name = name
        self.definition = definition
        self.documentCount = documentCount
        self.maxDocumentID = maxDocumentID
        self.termCount = termCount
        self.recordCount = recordCount
        self.isIndexing = isIndexing
        self.percentIndexed = percentIndexed
        self.indexingFailures = indexingFailures
        self.totalIndexingTime = totalIndexingTime
        self.useCount = useCount
        self.isCleaning = isCleaning
        self.memory = memory
        self.totalMemoryMegabytes = totalMemoryMegabytes
        self.averages = averages
        self.errors = errors
        self.fieldStatistics = fieldStatistics
        self.garbageCollection = garbageCollection
        self.cursors = cursors
        self.dialects = dialects
        self.otherStatistics = otherStatistics
    }

    /// Reads `FT.INFO`’s reply: RESP2’s flat key-value list or RESP3’s map (and the `fields` list servers before
    /// search 2.0 sent instead of `attributes`). A field’s valueless flags (`SORTABLE`, `NOSTEM`…) count only where a
    /// key is expected, so a field literally named `SORTABLE` is read as the name it is.
    public init(reply: RedisValue) throws {
        guard let pairs = RedisSearchReplyReading.pairs(reply) else { throw RedisSearchReplyReading.invalid("index_name") }
        var info = RedisIndexInfo(name: "", definition: RedisIndexDefinition(name: ""))
        var definition = RedisIndexDefinition(name: "")
        var options: [String] = []
        for (key, value) in pairs {
            switch key {
            case "index_name":
                info.name = value.string ?? ""
            case "index_options":
                options = RedisSearchReplyReading.strings(value).map { $0.uppercased() }
            case "index_definition":
                RedisIndexInfo.readDefinition(value, into: &definition)
            case "attributes":
                definition.fields = (value.elements ?? []).map { RedisIndexInfo.readField($0, nameFirst: false) }
            case "fields":
                definition.fields = (value.elements ?? []).map { RedisIndexInfo.readField($0, nameFirst: true) }
            case "stopwords_list":
                definition.stopwords = RedisSearchReplyReading.strings(value)
            case "num_docs": info.documentCount = RedisSearchReplyReading.integer(value) ?? 0
            case "max_doc_id": info.maxDocumentID = RedisSearchReplyReading.integer(value) ?? 0
            case "num_terms": info.termCount = RedisSearchReplyReading.integer(value) ?? 0
            case "num_records": info.recordCount = RedisSearchReplyReading.integer(value) ?? 0
            case "indexing": info.isIndexing = (RedisSearchReplyReading.integer(value) ?? 0) != 0
            case "percent_indexed": info.percentIndexed = RedisSearchReplyReading.number(value) ?? 1
            case "hash_indexing_failures": info.indexingFailures = RedisSearchReplyReading.integer(value) ?? 0
            case "total_indexing_time": info.totalIndexingTime = RedisSearchReplyReading.number(value)
            case "number_of_uses": info.useCount = RedisSearchReplyReading.integer(value)
            case "cleaning": info.isCleaning = (RedisSearchReplyReading.integer(value) ?? 0) != 0
            case "gc_stats": info.garbageCollection = RedisIndexInfo.statistics(value)
            case "cursor_stats": info.cursors = RedisIndexInfo.statistics(value)
            case "dialect_stats": info.dialects = RedisIndexInfo.statistics(value)
            case "Index Errors": info.errors = RedisIndexErrors(value)
            case "field statistics": info.fieldStatistics = (value.elements ?? []).map(RedisIndexInfo.readFieldStatistics)
            default:
                let statistic = RedisIndexStatistic(key: key, reply: value)
                if key.hasSuffix("_mb") {
                    info.memory.append(statistic)
                    if key == "total_index_memory_sz_mb" { info.totalMemoryMegabytes = statistic.number }
                } else if key == "total_inverted_index_blocks" {
                    info.memory.append(statistic)
                } else if key.hasSuffix("_avg") {
                    info.averages.append(statistic)
                } else {
                    info.otherStatistics.append(statistic)
                }
            }
        }
        definition.name = info.name
        definition.maxTextFields = options.contains("MAXTEXTFIELDS")
        definition.noOffsets = options.contains("NOOFFSETS")
        definition.noHighlights = options.contains("NOHL")
        definition.noFields = options.contains("NOFIELDS")
        definition.noFrequencies = options.contains("NOFREQS")
        definition.skipInitialScan = options.contains("SKIPINITIALSCAN")
        info.definition = definition
        self = info
    }

    private static func readDefinition(_ value: RedisValue, into definition: inout RedisIndexDefinition) {
        for (key, value) in RedisSearchReplyReading.pairs(value) ?? [] {
            switch key {
            case "key_type": definition.keyType = RedisIndexKeyType(rawValue: (value.string ?? "HASH").uppercased()) ?? .hash
            case "prefixes": definition.prefixes = RedisSearchReplyReading.strings(value).filter { !$0.isEmpty }
            case "filter": definition.filter = value.string
            case "default_language", "language": definition.language = value.string
            case "language_field": definition.languageField = value.string
            case "default_score":
                let score = RedisSearchReplyReading.number(value)
                definition.score = score == 1 ? nil : score
            case "score_field": definition.scoreField = value.string
            case "payload_field": definition.payloadField = value.string
            case "indexes_all": definition.indexesAll = value.string?.lowercased() == "true" ? true : nil
            default: break
            }
        }
    }

    private static let fieldFlags: Set<String> = ["SORTABLE", "UNF", "NOSTEM", "NOINDEX", "CASESENSITIVE", "WITHSUFFIXTRIE", "INDEXEMPTY",
                                                  "INDEXMISSING"]

    /// Reads one attribute: a RESP3 map (with a `flags` list), or a RESP2 list of keys, values and flags.
    static func readField(_ value: RedisValue, nameFirst: Bool) -> RedisIndexField {
        var pairs: [(key: String, value: RedisValue)]
        var flags: [String]
        var identifier: String?
        if case .map = value {
            pairs = RedisSearchReplyReading.pairs(value) ?? []
            flags = RedisSearchReplyReading.strings(RedisSearchReplyReading.value("flags", in: pairs)).map { $0.uppercased() }
        } else {
            var elements = value.elements ?? []
            if nameFirst, !elements.isEmpty { identifier = elements.removeFirst().string }
            (pairs, flags) = RedisSearchReplyReading.pairsAndFlags(elements, flags: fieldFlags)
        }
        var field = RedisIndexField(identifier: identifier ?? "", type: .text)
        var vector = RedisIndexVectorOptions()
        var isVector = false
        for (key, value) in pairs {
            let text = value.string ?? ""
            switch key.lowercased() {
            case "identifier": field.identifier = text
            case "attribute": field.alias = text
            case "type":
                field.type = RedisIndexFieldType(rawValue: text.uppercased()) ?? .text
                isVector = field.type == .vector
            case "weight":
                let weight = RedisSearchReplyReading.number(value)
                field.weight = weight == 1 ? nil : weight
            case "separator": field.separator = text.isEmpty || text == "," ? nil : text
            case "coord_system": field.geoShapeSystem = RedisIndexGeoShapeSystem(rawValue: text.uppercased())
            case "phonetic": field.phonetic = RedisIndexPhonetic(rawValue: text.lowercased())
            case "flags": break
            case "algorithm": vector.algorithm = RedisIndexVectorAlgorithm(rawValue: text.uppercased()) ?? .flat
            case "data_type": vector.dataType = RedisIndexVectorType(rawValue: text.uppercased()) ?? .float32
            case "dim": vector.dimensions = RedisSearchReplyReading.integer(value).map(Int.init)
            case "distance_metric": vector.distanceMetric = RedisIndexDistanceMetric(rawValue: text.uppercased()) ?? .cosine
            case "initial_cap": vector.initialCapacity = RedisSearchReplyReading.integer(value).map(Int.init)
            case "block_size": vector.blockSize = RedisSearchReplyReading.integer(value).map(Int.init)
            case "m": vector.maxEdges = RedisSearchReplyReading.integer(value).map(Int.init)
            case "ef_construction": vector.efConstruction = RedisSearchReplyReading.integer(value).map(Int.init)
            case "ef_runtime": vector.efRuntime = RedisSearchReplyReading.integer(value).map(Int.init)
            case "epsilon": vector.epsilon = RedisSearchReplyReading.number(value)
            case "compression":
                if let compression = RedisIndexVectorCompression.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(text) == .orderedSame }) {
                    vector.compression = compression
                } else {
                    vector.otherParameters.append(RedisIndexProperty(name: key, value: text))
                }
            case "construction_window_size": vector.constructionWindowSize = RedisSearchReplyReading.integer(value).map(Int.init)
            case "graph_max_degree": vector.graphMaxDegree = RedisSearchReplyReading.integer(value).map(Int.init)
            case "search_window_size": vector.searchWindowSize = RedisSearchReplyReading.integer(value).map(Int.init)
            case "training_threshold": vector.trainingThreshold = RedisSearchReplyReading.integer(value).map(Int.init)
            case "reduce": vector.reducedDimensions = RedisSearchReplyReading.integer(value).map(Int.init)
            default:
                let property = RedisIndexProperty(name: key, value: RedisSearchReplyReading.display(value))
                if isVector { vector.otherParameters.append(property) } else { field.otherProperties.append(property) }
            }
        }
        if field.alias == field.identifier { field.alias = nil }
        for flag in flags {
            switch flag {
            case "SORTABLE": field.isSortable = true
            case "UNF": field.isUnnormalized = true
            case "NOSTEM": field.noStemming = true
            case "NOINDEX": field.isNotIndexed = true
            case "CASESENSITIVE": field.isCaseSensitive = true
            case "WITHSUFFIXTRIE": field.withSuffixTrie = true
            case "INDEXEMPTY": field.indexesEmpty = true
            case "INDEXMISSING": field.indexesMissing = true
            default: field.otherProperties.append(RedisIndexProperty(name: flag, value: ""))
            }
        }
        if field.type == .vector { field.vector = vector }
        if field.type == .numeric || field.type == .geo || field.type == .geoShape {
            // The server reports UNF on every sortable non-text field; it isn’t an option there.
            field.isUnnormalized = false
        }
        return field
    }

    private static func readFieldStatistics(_ value: RedisValue) -> RedisIndexFieldStatistics {
        var statistics = RedisIndexFieldStatistics(identifier: "", attribute: "")
        for (key, value) in RedisSearchReplyReading.pairs(value) ?? [] {
            switch key {
            case "identifier": statistics.identifier = value.string ?? ""
            case "attribute": statistics.attribute = value.string ?? ""
            case "Index Errors": statistics.errors = RedisIndexErrors(value)
            default: statistics.statistics.append(RedisIndexStatistic(key: key, reply: value))
            }
        }
        return statistics
    }

    private static func statistics(_ value: RedisValue) -> [RedisIndexStatistic] {
        (RedisSearchReplyReading.pairs(value) ?? []).map { RedisIndexStatistic(key: $0.key, reply: $0.value) }
    }

    // MARK: Questions about the index

    /// The field with this name (alias or identifier).
    public func field(named name: String) -> RedisIndexField? { definition.field(named: name) }

    /// The field types the index has, in the order the index list shows badges for them.
    public var fieldTypes: [RedisIndexFieldType] {
        RedisIndexFieldType.allCases.filter { type in fields.contains { $0.type == type } }
    }

    /// Whether the index reads this key: its type is the index’s, and the index has no prefixes or one of them starts
    /// the key’s name (byte for byte). An index’s FILTER isn’t checked.
    public func covers(_ key: RedisKey, type: RedisKeyType) -> Bool {
        guard RedisIndexKeyType(keyType: type) == definition.keyType else { return false }
        let prefixes = definition.prefixes.filter { !$0.isEmpty }
        return prefixes.isEmpty || prefixes.contains { key.bytes.starts(with: Data($0.utf8)) }
    }

    /// Whether anything went wrong while indexing.
    public var hasIndexingErrors: Bool { indexingFailures > 0 || errors.hasErrors }
}
