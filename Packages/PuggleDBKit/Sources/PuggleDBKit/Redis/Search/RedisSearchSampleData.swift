import Foundation

// MARK: Sample data for trying search

/// A search worth trying on a sample dataset, made in the visual query builder.
public struct RedisSearchSampleSearch: Hashable, Sendable, Identifiable {
    /// Its name, as the list of samples shows it.
    public var title: String
    /// What it is, in a sentence.
    public var summary: String
    /// The search, ready to open in the builder or run.
    public var builder: RedisQueryBuilder

    public var id: String { title }

    public init(title: String, summary: String, builder: RedisQueryBuilder) {
        self.title = title
        self.summary = summary
        self.builder = builder
    }
}

/// A small dataset for trying search, with the index that makes it searchable and some searches to start with.
public struct RedisSearchSampleDataset: Hashable, Sendable, Identifiable {
    /// Which dataset.
    public enum ID: String, Hashable, Sendable, CaseIterable {
        /// Dogs waiting for a home, as hashes.
        case adoptableDogs
        /// Puppies in foster homes, as JSON documents.
        case fosterPuppies
    }

    /// Which dataset it is.
    public var id: ID
    /// Its name, as the list of samples shows it.
    public var title: String
    /// What it is, in a sentence.
    public var summary: String
    /// Whether its keys are hashes or JSON documents.
    public var keyType: RedisIndexKeyType
    /// The index that makes the keys searchable.
    public var index: RedisIndexDefinition
    /// The keys it writes, in order.
    public var keys: [RedisKey]
    /// The commands that write them (`HSET`, or `JSON.SET … NX`).
    public var commands: [RedisCommand]
    /// Searches worth trying on it.
    public var sampleSearches: [RedisSearchSampleSearch]

    public init(id: ID, title: String, summary: String, keyType: RedisIndexKeyType, index: RedisIndexDefinition, keys: [RedisKey],
                commands: [RedisCommand], sampleSearches: [RedisSearchSampleSearch]) {
        self.id = id
        self.title = title
        self.summary = summary
        self.keyType = keyType
        self.index = index
        self.keys = keys
        self.commands = commands
        self.sampleSearches = sampleSearches
    }

    /// Why the dataset can’t be loaded on a server (it has no search, or no JSON for the JSON dataset); nil when it
    /// can.
    public func missingRequirement(on server: RedisServerInfo) -> String? {
        let capabilities = server.capabilities
        if !capabilities.search { return "This database doesn’t include search, so the sample data couldn’t be searched." }
        if let version = capabilities.searchVersion, version < RedisVersion(2, 4) {
            return "The sample data has a vector field, which needs search 2.4 or later; this server has \(version)."
        }
        if keyType == .json && !capabilities.json { return "This database doesn’t include JSON, which the puppies are stored as." }
        return nil
    }

    /// The dataset with every key, the index’s name and its prefix put under a namespace (`try:` makes `try:dog:1`
    /// and `try:idx:dogs`), so it can be loaded beside data that uses the same names.
    public func namespaced(_ namespace: String) -> RedisSearchSampleDataset {
        guard !namespace.isEmpty else { return self }
        var copy = self
        let prefix = Data(namespace.utf8)
        copy.keys = keys.map { RedisKey(prefix + $0.bytes) }
        copy.commands = commands.map { command in
            var arguments = command.arguments
            if arguments.count > 1 { arguments[1] = prefix + arguments[1] }
            return RedisCommand(arguments: arguments)
        }
        copy.index.name = namespace + index.name
        copy.index.prefixes = index.prefixes.map { namespace + $0 }
        copy.sampleSearches = sampleSearches.map { search in
            var search = search
            search.builder.index = copy.index.name
            return search
        }
        return copy
    }
}

/// What loading a sample dataset did.
public struct RedisSearchSampleLoad: Hashable, Sendable {
    /// The index made for it.
    public var index: String
    /// How many keys were written.
    public var keyCount: Int
    /// Where the index had to be made besides the server that answered (a cluster without a search coordinator).
    public var change: RedisIndexChange

    public init(index: String, keyCount: Int, change: RedisIndexChange) {
        self.index = index
        self.keyCount = keyCount
        self.change = change
    }
}

/// Why a sample dataset wasn’t loaded.
public enum RedisSearchSampleDataError: Error, Hashable, Sendable, LocalizedError {
    /// The server can’t hold it: no search, or no JSON.
    case unavailable(String)
    /// An index with its name exists already.
    case indexExists(String)
    /// Some of its keys exist already; nothing was written.
    case keysExist(count: Int, example: String)
    /// A write failed, with the server’s message.
    case writeFailed(String)

    public var errorDescription: String? {
        switch self {
        case .unavailable(let reason): reason
        case .indexExists(let name):
            "There’s already an index named “\(name)”. Drop it first, or load the sample data under a namespace."
        case .keysExist(let count, let example):
            "\(count == 1 ? "A key" : "\(count) keys") the sample data would write already exist\(count == 1 ? "s" : ""), such as “\(example)”. Nothing was written, so nothing was overwritten; load it under a namespace instead."
        case .writeFailed(let message): "The sample data couldn’t be written: \(message)"
        }
    }
}

/// Sample data for trying search, written for PuggleDB: dogs waiting for a home (hashes) and puppies in foster homes
/// (JSON documents). Each has names and stories to search as text, breeds and traits as tags, ages and fees as
/// numbers, where they are as points, and a small made-up 8-number “personality” vector (playful, energetic, cuddly,
/// independent, curious, calm, sociable, trainable) for finding dogs alike.
public enum RedisSearchSampleData {
    /// Both datasets.
    public static let datasets: [RedisSearchSampleDataset] = [adoptableDogs, fosterPuppies]

    /// Loads a dataset into database 0 (the only one search indexes read): checks that the server can hold it, that
    /// its index doesn’t exist and that none of its keys do, then writes the keys and makes the index in one pipeline,
    /// and checks every reply. It never overwrites anything.
    @discardableResult
    public static func load(_ dataset: RedisSearchSampleDataset, namespace: String = "", session: any RedisSession) async throws -> RedisSearchSampleLoad {
        let dataset = dataset.namespaced(namespace)
        if let reason = dataset.missingRequirement(on: session.server) { throw RedisSearchSampleDataError.unavailable(reason) }
        if try await RedisIndexes.names(session: session).contains(dataset.index.name) {
            throw RedisSearchSampleDataError.indexExists(dataset.index.name)
        }
        let exists = try await session.pipeline(dataset.keys.map { RedisCommand("EXISTS", RedisArgument($0.bytes)) }, database: RedisIndexes.database)
        let existing = zip(dataset.keys, exists).filter { ($0.1.int ?? 0) > 0 }.map(\.0)
        if let first = existing.first { throw RedisSearchSampleDataError.keysExist(count: existing.count, example: first.text) }
        let create = dataset.index.command
        let replies = try await session.pipeline(dataset.commands + [create], database: RedisIndexes.database)
        for (command, reply) in zip(dataset.commands + [create], replies) {
            if let error = reply.error {
                throw RedisSearchSampleDataError.writeFailed(RedisSearchError(error, command: command).errorDescription ?? error.message)
            }
            if command.name == "JSON.SET", reply.isNull {
                throw RedisSearchSampleDataError.keysExist(count: 1, example: String(decoding: command.arguments[1], as: UTF8.self))
            }
        }
        guard replies.count == dataset.commands.count + 1, replies.last?.string?.uppercased() == "OK" else {
            throw RedisSearchSampleDataError.writeFailed("The index wasn’t made.")
        }
        let change = try await RedisIndexes.spreadToEveryPrimary(dataset.index, session: session)
        return RedisSearchSampleLoad(index: dataset.index.name, keyCount: dataset.keys.count, change: change)
    }

    // MARK: The dogs

    /// Dogs waiting for a home, as hashes `dog:1` to `dog:20`, with the index `idx:dogs`.
    public static let adoptableDogs: RedisSearchSampleDataset = {
        let keys = dogs.indices.map { RedisKey("dog:\($0 + 1)") }
        let commands = zip(keys, dogs).map { key, dog in
            RedisCommand("HSET", arguments: [RedisArgument(key.bytes), "name", RedisArgument(dog.name), "breed", RedisArgument(dog.breed),
                                              "age", RedisArgument(dog.age), "size", RedisArgument(dog.size), "weight", RedisArgument(dog.weight),
                                              "good_with", RedisArgument(dog.goodWith), "story", RedisArgument(dog.story), "shelter", RedisArgument(dog.shelter),
                                              "location", RedisArgument(RedisArgument.text(dog.longitude) + "," + RedisArgument.text(dog.latitude)),
                                              "arrived", RedisArgument(dog.arrived),
                                              "personality", RedisArgument(RedisQueryBuilderVectorEncoding.encode(dog.personality, as: .float32))])
        }
        let index = RedisIndexDefinition(name: "idx:dogs", keyType: .hash, prefixes: ["dog:"], fields: [
            RedisIndexField(identifier: "name", type: .text, isSortable: true),
            RedisIndexField(identifier: "breed", type: .tag, isSortable: true),
            RedisIndexField(identifier: "age", type: .numeric, isSortable: true),
            RedisIndexField(identifier: "size", type: .tag),
            RedisIndexField(identifier: "weight", type: .numeric),
            RedisIndexField(identifier: "good_with", type: .tag),
            RedisIndexField(identifier: "story", type: .text),
            RedisIndexField(identifier: "shelter", type: .tag),
            RedisIndexField(identifier: "location", type: .geo),
            RedisIndexField(identifier: "arrived", type: .numeric, isSortable: true),
            RedisIndexField(identifier: "personality", type: .vector,
                            vector: RedisIndexVectorOptions(algorithm: .flat, dataType: .float32, dimensions: 8, distanceMetric: .cosine)),
        ])
        return RedisSearchSampleDataset(id: .adoptableDogs, title: "Adoptable dogs",
                                        summary: "Twenty dogs waiting for a home, stored as hashes: their names, breeds, ages, sizes, stories, shelters and a little personality vector.",
                                        keyType: .hash, index: index, keys: keys, commands: commands, sampleSearches: dogSearches)
    }()

    private static var dogSearches: [RedisSearchSampleSearch] {
        func clause(_ field: String?, _ condition: RedisQueryBuilderCondition) -> RedisQueryBuilderItem {
            .clause(RedisQueryBuilderClause(field: field, condition: condition))
        }
        var small = RedisQueryBuilder(index: "idx:dogs", root: RedisQueryBuilderGroup(items: [
            clause("size", .tag(RedisQueryBuilderTagMatch(values: ["small"]))),
            clause("good_with", .tag(RedisQueryBuilderTagMatch(values: ["kids"]))),
        ]))
        small.options.returnFields = ["name", "breed", "age"].map { RedisQueryBuilderReturnField(field: $0) }
        small.options.sortBy = RedisQueryBuilderSort(field: "age")
        var naps = RedisQueryBuilder(index: "idx:dogs", root: RedisQueryBuilderGroup(items: [
            clause("story", .text(RedisQueryBuilderTextMatch(mode: .words, text: "nap"))),
        ]))
        naps.options.returnFields = ["name", "story"].map { RedisQueryBuilderReturnField(field: $0) }
        naps.options.highlight = RedisQueryBuilderHighlight(fields: ["story"])
        var portland = RedisQueryBuilder(index: "idx:dogs", root: RedisQueryBuilderGroup(items: [
            clause("location", .geo(RedisQueryBuilderGeoRadius(longitude: -122.6765, latitude: 45.5231, radius: 50, unit: .kilometers))),
        ]))
        portland.options.returnFields = ["name", "shelter", "location"].map { RedisQueryBuilderReturnField(field: $0) }
        var alike = RedisQueryBuilder(index: "idx:dogs")
        alike.vectorSearch = RedisQueryBuilderVectorSearch(field: "personality", k: 3,
                                                           vector: RedisQueryBuilderVector(source: .numbers(dogs[0].personality), dataType: .float32, dimensions: 8),
                                                           scoreAlias: "distance")
        alike.options.returnFields = ["name", "breed", "distance"].map { RedisQueryBuilderReturnField(field: $0) }
        alike.options.sortBy = RedisQueryBuilderSort(field: "distance")
        var shelters = RedisQueryBuilder(index: "idx:dogs", mode: .aggregate)
        shelters.pipeline = [
            RedisAggregateStep(operation: .groupBy(RedisAggregateGroupBy(properties: ["shelter"], reducers: [
                RedisAggregateReducer(function: .count, alias: "dogs"),
                RedisAggregateReducer(function: .average, property: "age", alias: "average_age"),
            ]))),
            RedisAggregateStep(operation: .sortBy(RedisAggregateSortBy(keys: [RedisAggregateSortKey(property: "dogs", ascending: false)], max: 10))),
        ]
        return [
            RedisSearchSampleSearch(title: "Small dogs good with kids", summary: "Two tags at once, youngest first.", builder: small),
            RedisSearchSampleSearch(title: "Dogs who love a nap", summary: "A word in their stories, highlighted (naps count too).", builder: naps),
            RedisSearchSampleSearch(title: "Dogs near Portland", summary: "Everyone within 50 km of a point.", builder: portland),
            RedisSearchSampleSearch(title: "Dogs most like Biscuit", summary: "The three nearest personality vectors.", builder: alike),
            RedisSearchSampleSearch(title: "Dogs per shelter", summary: "An aggregation: how many dogs each shelter has, and their average age.", builder: shelters),
        ]
    }

    // MARK: The puppies

    /// Puppies in foster homes, as JSON documents `pup:1` to `pup:12`, with the index `idx:pups`.
    public static let fosterPuppies: RedisSearchSampleDataset = {
        let keys = pups.indices.map { RedisKey("pup:\($0 + 1)") }
        let commands = zip(keys, pups).map { key, pup in
            RedisCommand("JSON.SET", RedisArgument(key.bytes), "$", RedisArgument(pup.json), "NX")
        }
        let index = RedisIndexDefinition(name: "idx:pups", keyType: .json, prefixes: ["pup:"], fields: [
            RedisIndexField(identifier: "$.name", alias: "name", type: .text, isSortable: true),
            RedisIndexField(identifier: "$.breed", alias: "breed", type: .tag),
            RedisIndexField(identifier: "$.age", alias: "age", type: .numeric, isSortable: true),
            RedisIndexField(identifier: "$.fee", alias: "fee", type: .numeric),
            RedisIndexField(identifier: "$.vaccinated", alias: "vaccinated", type: .tag),
            RedisIndexField(identifier: "$.traits[*]", alias: "traits", type: .tag),
            RedisIndexField(identifier: "$.foster.city", alias: "city", type: .tag),
            RedisIndexField(identifier: "$.foster.location", alias: "location", type: .geo),
            RedisIndexField(identifier: "$.bio", alias: "bio", type: .text),
            RedisIndexField(identifier: "$.personality", alias: "personality", type: .vector,
                            vector: RedisIndexVectorOptions(algorithm: .hnsw, dataType: .float32, dimensions: 8, distanceMetric: .cosine)),
        ])
        return RedisSearchSampleDataset(id: .fosterPuppies, title: "Foster puppies",
                                        summary: "Twelve puppies in foster homes, stored as JSON: their names, breeds, ages, fees, traits, foster cities and a personality vector.",
                                        keyType: .json, index: index, keys: keys, commands: commands, sampleSearches: pupSearches)
    }()

    private static var pupSearches: [RedisSearchSampleSearch] {
        func clause(_ field: String?, _ condition: RedisQueryBuilderCondition) -> RedisQueryBuilderItem {
            .clause(RedisQueryBuilderClause(field: field, condition: condition))
        }
        var ready = RedisQueryBuilder(index: "idx:pups", root: RedisQueryBuilderGroup(items: [
            clause("vaccinated", .tag(RedisQueryBuilderTagMatch(values: ["true"]))),
            clause("fee", .numeric(RedisQueryBuilderRange(maximum: 250, excludesMaximum: true))),
        ]))
        ready.options.returnFields = ["name", "fee", "city"].map { RedisQueryBuilderReturnField(field: $0) }
        ready.options.sortBy = RedisQueryBuilderSort(field: "age")
        var playful = RedisQueryBuilder(index: "idx:pups", root: RedisQueryBuilderGroup(items: [
            clause("traits", .tag(RedisQueryBuilderTagMatch(values: ["curious", "playful"]))),
        ]))
        playful.options.returnFields = ["name", "traits"].map { RedisQueryBuilderReturnField(field: $0) }
        var alike = RedisQueryBuilder(index: "idx:pups")
        alike.vectorSearch = RedisQueryBuilderVectorSearch(field: "personality", k: 3,
                                                           vector: RedisQueryBuilderVector(source: .numbers(pups[0].personality), dataType: .float32, dimensions: 8),
                                                           scoreAlias: "distance")
        alike.options.returnFields = ["name", "breed", "distance"].map { RedisQueryBuilderReturnField(field: $0) }
        alike.options.sortBy = RedisQueryBuilderSort(field: "distance")
        var fees = RedisQueryBuilder(index: "idx:pups", mode: .aggregate)
        fees.pipeline = [
            RedisAggregateStep(operation: .groupBy(RedisAggregateGroupBy(properties: ["city"], reducers: [
                RedisAggregateReducer(function: .average, property: "fee", alias: "average_fee"),
                RedisAggregateReducer(function: .toList, property: "name", alias: "puppies"),
            ]))),
            RedisAggregateStep(operation: .sortBy(RedisAggregateSortBy(keys: [RedisAggregateSortKey(property: "average_fee")], max: 10))),
        ]
        return [
            RedisSearchSampleSearch(title: "Vaccinated, under 250", summary: "A tag and a range: puppies ready to go home for less than 250.", builder: ready),
            RedisSearchSampleSearch(title: "Curious or playful", summary: "Any of two values in a list of traits.", builder: playful),
            RedisSearchSampleSearch(title: "Puppies most like Fennel", summary: "The three nearest personality vectors.", builder: alike),
            RedisSearchSampleSearch(title: "Fees by city", summary: "An aggregation: the average fee in each foster city, with the puppies there.", builder: fees),
        ]
    }

    // MARK: The data

    struct Dog {
        var name: String
        var breed: String
        var age: Double
        var size: String
        var weight: Double
        var goodWith: String
        var shelter: String
        var longitude: Double
        var latitude: Double
        var arrived: Int
        var story: String
        var personality: [Double]
    }

    struct Pup {
        var name: String
        var breed: String
        var age: Double
        var fee: Double
        var vaccinated: Bool
        var traits: [String]
        var city: String
        var longitude: Double
        var latitude: Double
        var bio: String
        var personality: [Double]

        /// The document as JSON, its keys in a fixed order.
        var json: String {
            func string(_ text: String) -> String {
                "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
            }
            func number(_ value: Double) -> String { RedisArgument.text(value) }
            let location = number(longitude) + "," + number(latitude)
            return "{\"name\":\(string(name)),\"breed\":\(string(breed)),\"age\":\(number(age)),\"fee\":\(number(fee)),"
                + "\"vaccinated\":\(vaccinated),\"traits\":[\(traits.map(string).joined(separator: ","))],"
                + "\"foster\":{\"city\":\(string(city)),\"location\":\(string(location))},\"bio\":\(string(bio)),"
                + "\"personality\":[\(personality.map(number).joined(separator: ","))]}"
        }
    }

    static let dogs: [Dog] = [
        Dog(name: "Biscuit", breed: "Beagle", age: 3, size: "medium", weight: 11, goodWith: "kids,dogs", shelter: "Puddle Lane Rescue", longitude: -122.6645, latitude: 45.5031,
            arrived: 1789387200, story: "Follows his nose everywhere and howls a little song whenever the treat jar opens.",
            personality: [0.8, 0.7, 0.6, 0.4, 0.9, 0.4, 0.8, 0.5]),
        Dog(name: "Pickles", breed: "Pug", age: 6, size: "small", weight: 8, goodWith: "kids,cats", shelter: "Biscuit Hill Shelter", longitude: -122.3501, latitude: 47.6162,
            arrived: 1785672000, story: "A champion snorer who believes every lap was made for her. Prefers short walks and long naps.",
            personality: [0.5, 0.3, 0.95, 0.2, 0.4, 0.8, 0.7, 0.5]),
        Dog(name: "Waffles", breed: "Corgi", age: 2, size: "small", weight: 12, goodWith: "kids,dogs,cats", shelter: "Wagtail Commons", longitude: -122.4223, latitude: 47.2679,
            arrived: 1792584000, story: "Herds the vacuum cleaner, the cat and now and then the mail carrier. Very proud of his fluffy rear.",
            personality: [0.9, 0.8, 0.7, 0.3, 0.8, 0.3, 0.8, 0.7]),
        Dog(name: "Juniper", breed: "Border Collie", age: 4, size: "medium", weight: 17, goodWith: "dogs", shelter: "Snoozy Hollow", longitude: -123.1168, latitude: 44.0601,
            arrived: 1785412800, story: "Learns a new trick before you finish saying it. Needs a job, a ball and a big back yard.",
            personality: [0.8, 0.95, 0.4, 0.5, 0.9, 0.2, 0.6, 0.95]),
        Dog(name: "Maple", breed: "Golden Retriever", age: 8, size: "large", weight: 30, goodWith: "kids,dogs,cats", shelter: "Puddle Lane Rescue", longitude: -122.7015, latitude: 45.5541,
            arrived: 1781179200, story: "A gentle senior who greets everyone with a sock in her mouth. Loves sunbeams and slow strolls.",
            personality: [0.6, 0.4, 0.9, 0.2, 0.5, 0.9, 0.95, 0.8]),
        Dog(name: "Noodle", breed: "Dachshund", age: 5, size: "small", weight: 9, goodWith: "kids", shelter: "Biscuit Hill Shelter", longitude: -122.3051, latitude: 47.5942,
            arrived: 1790683200, story: "Long dog, short legs, enormous opinions. Burrows under every blanket in the house.",
            personality: [0.7, 0.5, 0.85, 0.6, 0.7, 0.5, 0.5, 0.4]),
        Dog(name: "Pepper", breed: "Schnauzer", age: 7, size: "medium", weight: 14, goodWith: "dogs", shelter: "Wagtail Commons", longitude: -122.4553, latitude: 47.2269,
            arrived: 1779192000, story: "Keeps a watchful eye on the street from the window and reports every squirrel.",
            personality: [0.5, 0.6, 0.5, 0.6, 0.8, 0.5, 0.4, 0.6]),
        Dog(name: "Dumpling", breed: "Basset Hound", age: 9, size: "medium", weight: 24, goodWith: "kids,dogs,cats", shelter: "Snoozy Hollow", longitude: -123.0678, latitude: 44.0741,
            arrived: 1775649600, story: "Ears like velvet curtains. Will trade any toy for a nap in a sunny spot.",
            personality: [0.3, 0.2, 0.8, 0.5, 0.6, 0.95, 0.7, 0.3]),
        Dog(name: "Clover", breed: "Whippet", age: 3, size: "medium", weight: 13, goodWith: "kids,dogs", shelter: "Puddle Lane Rescue", longitude: -122.6415, latitude: 45.5281,
            arrived: 1791028800, story: "Zooms around the yard at full speed, then folds into a quiet couch potato.",
            personality: [0.8, 0.9, 0.7, 0.4, 0.5, 0.6, 0.7, 0.6]),
        Dog(name: "Ziggy", breed: "Jack Russell Terrier", age: 2, size: "small", weight: 7, goodWith: "dogs", shelter: "Biscuit Hill Shelter", longitude: -122.3281, latitude: 47.6342,
            arrived: 1793620800, story: "A small dog with a big bounce. Can jump surprisingly high for a cube of cheese.",
            personality: [0.95, 0.95, 0.4, 0.6, 0.9, 0.1, 0.6, 0.5]),
        Dog(name: "Olive", breed: "Labrador Retriever", age: 1, size: "large", weight: 25, goodWith: "kids,dogs,cats", shelter: "Wagtail Commons", longitude: -122.4133, latitude: 47.2439,
            arrived: 1794744000, story: "Young and wiggly. Loves water, fetch and anyone holding a tennis ball.",
            personality: [0.95, 0.9, 0.8, 0.2, 0.8, 0.3, 0.95, 0.7]),
        Dog(name: "Mochi", breed: "Shiba Inu", age: 4, size: "small", weight: 10, goodWith: "dogs", shelter: "Snoozy Hollow", longitude: -123.1028, latitude: 44.0331,
            arrived: 1787572800, story: "An independent thinker with a dramatic scream. Very tidy, very clever and very much his own dog.",
            personality: [0.5, 0.6, 0.3, 0.95, 0.7, 0.6, 0.3, 0.4]),
        Dog(name: "Bramble", breed: "Mixed", age: 5, size: "medium", weight: 18, goodWith: "kids,dogs", shelter: "Puddle Lane Rescue", longitude: -122.6845, latitude: 45.4891,
            arrived: 1783425600, story: "A scruffy mix of everything wonderful. Loves muddy hikes and a warm towel afterward.",
            personality: [0.7, 0.7, 0.7, 0.5, 0.8, 0.5, 0.8, 0.6]),
        Dog(name: "Turnip", breed: "Chihuahua", age: 10, size: "small", weight: 3, goodWith: "cats", shelter: "Biscuit Hill Shelter", longitude: -122.3611, latitude: 47.5852,
            arrived: 1774612800, story: "A tiny senior gentleman who wears sweaters with pride and guards his favorite pillow.",
            personality: [0.4, 0.3, 0.8, 0.7, 0.5, 0.7, 0.3, 0.4]),
        Dog(name: "Hazel", breed: "Australian Shepherd", age: 3, size: "medium", weight: 20, goodWith: "kids,dogs", shelter: "Wagtail Commons", longitude: -122.4683, latitude: 47.2719,
            arrived: 1788868800, story: "Bright, busy and eager to please. Would love an active family and agility classes.",
            personality: [0.85, 0.95, 0.6, 0.4, 0.9, 0.2, 0.7, 0.9]),
        Dog(name: "Rocket", breed: "Greyhound", age: 6, size: "large", weight: 29, goodWith: "kids,dogs", shelter: "Snoozy Hollow", longitude: -123.0588, latitude: 44.0221,
            arrived: 1782820800, story: "A retired racer who now prefers sprinting to the sofa. Calm, polite and a little shy.",
            personality: [0.4, 0.5, 0.7, 0.5, 0.4, 0.9, 0.5, 0.7]),
        Dog(name: "Pippin", breed: "Poodle", age: 2, size: "medium", weight: 16, goodWith: "kids,dogs,cats", shelter: "Puddle Lane Rescue", longitude: -122.6675, latitude: 45.5631,
            arrived: 1791806400, story: "Curly, clever and quick to learn. Thinks bath time is a spa day.",
            personality: [0.8, 0.7, 0.7, 0.4, 0.85, 0.5, 0.8, 0.9]),
        Dog(name: "Sprout", breed: "Bernese Mountain Dog", age: 1, size: "large", weight: 38, goodWith: "kids,dogs,cats", shelter: "Biscuit Hill Shelter", longitude: -122.3111, latitude: 47.6422,
            arrived: 1795176000, story: "A gentle giant in training. Leans on your legs to say hello.",
            personality: [0.7, 0.5, 0.95, 0.2, 0.6, 0.7, 0.9, 0.6]),
        Dog(name: "Basil", breed: "Boxer", age: 4, size: "large", weight: 27, goodWith: "kids,dogs", shelter: "Wagtail Commons", longitude: -122.4313, latitude: 47.2859,
            arrived: 1786881600, story: "Bouncy, goofy and always ready to play. Does a happy wiggle dance at the door.",
            personality: [0.95, 0.85, 0.8, 0.3, 0.7, 0.3, 0.9, 0.6]),
        Dog(name: "Tofu", breed: "Husky", age: 3, size: "large", weight: 23, goodWith: "dogs", shelter: "Snoozy Hollow", longitude: -123.1238, latitude: 44.0651,
            arrived: 1793102400, story: "Talks back in long, chatty howls. Loves snow, running and escaping over fences.",
            personality: [0.85, 0.95, 0.5, 0.8, 0.8, 0.2, 0.7, 0.3]),
    ]

    static let pups: [Pup] = [
        Pup(name: "Fennel", breed: "Corgi", age: 0.4, fee: 250, vaccinated: true, traits: ["fluffy", "curious", "snorer"], city: "Portland", longitude: -122.6665, latitude: 45.5351,
            bio: "Short legs, big ears and a bark much louder than anyone expected.",
            personality: [0.9, 0.8, 0.7, 0.3, 0.9, 0.3, 0.8, 0.6]),
        Pup(name: "Marble", breed: "Dalmatian", age: 0.5, fee: 250, vaccinated: true, traits: ["spotty", "playful", "chewer"], city: "Seattle", longitude: -122.3461, latitude: 47.6152,
            bio: "Every spot is a different shape. Currently learning that shoes are not snacks.",
            personality: [0.95, 0.9, 0.6, 0.3, 0.8, 0.2, 0.8, 0.5]),
        Pup(name: "Gnocchi", breed: "Pug", age: 0.3, fee: 200, vaccinated: false, traits: ["snorer", "cuddly"], city: "Eugene", longitude: -123.0688, latitude: 44.0411,
            bio: "Fits in a shoebox and snores like a tractor.",
            personality: [0.6, 0.4, 0.95, 0.2, 0.5, 0.7, 0.8, 0.4]),
        Pup(name: "Pretzel", breed: "Dachshund", age: 0.6, fee: 225, vaccinated: true, traits: ["burrower", "brave"], city: "Tacoma", longitude: -122.4643, latitude: 47.2689,
            bio: "Digs tunnels in the laundry pile and guards them fiercely.",
            personality: [0.7, 0.6, 0.8, 0.6, 0.8, 0.4, 0.5, 0.4]),
        Pup(name: "Kiwi", breed: "Labrador Retriever", age: 0.5, fee: 275, vaccinated: true, traits: ["playful", "swimmer", "friendly"], city: "Portland", longitude: -122.6985, latitude: 45.5061,
            bio: "Jumps into every puddle on purpose.",
            personality: [0.95, 0.9, 0.8, 0.2, 0.8, 0.3, 0.95, 0.7]),
        Pup(name: "Nutmeg", breed: "Beagle", age: 0.7, fee: 200, vaccinated: true, traits: ["curious", "singer"], city: "Seattle", longitude: -122.3071, latitude: 47.5932,
            bio: "Practices her howl every morning at sunrise.",
            personality: [0.8, 0.7, 0.6, 0.4, 0.95, 0.4, 0.8, 0.5]),
        Pup(name: "Sushi", breed: "Shiba Inu", age: 0.4, fee: 300, vaccinated: false, traits: ["independent", "tidy"], city: "Tacoma", longitude: -122.4283, latitude: 47.2739,
            bio: "Grooms herself like a cat and quietly judges everyone.",
            personality: [0.5, 0.6, 0.3, 0.95, 0.7, 0.6, 0.3, 0.4]),
        Pup(name: "Pudding", breed: "Bernese Mountain Dog", age: 0.3, fee: 325, vaccinated: false, traits: ["fluffy", "gentle", "sleepy"], city: "Eugene", longitude: -123.1018, latitude: 44.0761,
            bio: "A round, sleepy cloud with paws.",
            personality: [0.6, 0.4, 0.95, 0.2, 0.5, 0.9, 0.9, 0.6]),
        Pup(name: "Scout", breed: "Australian Shepherd", age: 0.6, fee: 275, vaccinated: true, traits: ["clever", "energetic"], city: "Portland", longitude: -122.6485, latitude: 45.5171,
            bio: "Already herding the other puppies into neat rows.",
            personality: [0.85, 0.95, 0.6, 0.4, 0.9, 0.2, 0.7, 0.9]),
        Pup(name: "Taco", breed: "Chihuahua", age: 0.5, fee: 175, vaccinated: true, traits: ["brave", "tiny"], city: "Seattle", longitude: -122.3411, latitude: 47.5792,
            bio: "Weighs about as much as a burrito and is twice as spicy.",
            personality: [0.8, 0.8, 0.6, 0.7, 0.7, 0.3, 0.4, 0.4]),
        Pup(name: "Bean", breed: "Mixed", age: 0.4, fee: 150, vaccinated: true, traits: ["playful", "friendly", "chewer"], city: "Eugene", longitude: -123.0808, latitude: 44.0821,
            bio: "Nobody knows quite what Bean is, but everyone agrees Bean is great.",
            personality: [0.9, 0.8, 0.8, 0.4, 0.8, 0.4, 0.9, 0.6]),
        Pup(name: "Cricket", breed: "Whippet", age: 0.7, fee: 250, vaccinated: true, traits: ["fast", "cuddly"], city: "Tacoma", longitude: -122.4753, latitude: 47.2489,
            bio: "Runs laps of the garden, then sleeps under three blankets.",
            personality: [0.8, 0.9, 0.9, 0.4, 0.5, 0.6, 0.7, 0.6]),
    ]
}
