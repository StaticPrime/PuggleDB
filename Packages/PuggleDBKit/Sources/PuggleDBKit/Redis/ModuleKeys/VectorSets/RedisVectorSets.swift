import Foundation

/// Reading and editing vector set keys (Redis 8.0 and later) in one logical database: what `VINFO` says, elements in
/// pages with their attributes, an element’s vector and attributes, similarity searches, adding and removing elements,
/// and making a set. Element names are bytes. A server without vector sets throws `RedisVectorSetError.unavailable`.
public struct RedisVectorSets: Sendable {
    /// Elements per page in the element list.
    public static let pageSize = 10

    /// The session commands go through.
    public let session: any RedisSession
    /// The logical database the keys are in.
    public let database: Int

    /// Works with vector set keys in `database`, through `session`.
    public init(session: any RedisSession, database: Int) {
        self.session = session
        self.database = database
    }

    // MARK: The set

    /// How many elements the set has (`VCARD`); 0 when the key doesn’t exist.
    public func count(of key: RedisKey) async throws -> Int {
        try RedisModuleKeyReply.required(RedisModuleKeyReply.int(try await send(RedisCommand("VCARD", RedisArgument(key.bytes)))), "count")
    }

    /// The vectors’ dimension (`VDIM`).
    public func dimension(of key: RedisKey) async throws -> Int {
        try RedisModuleKeyReply.required(RedisModuleKeyReply.int(try await send(RedisCommand("VDIM", RedisArgument(key.bytes)))), "dimension")
    }

    /// What the server says about the set (`VINFO`): quantization, dimension, size, HNSW graph and attributes; nil
    /// when the key doesn’t exist.
    public func info(of key: RedisKey) async throws -> RedisVectorSetInfo? {
        let reply = try await send(RedisCommand("VINFO", RedisArgument(key.bytes)))
        if reply.isNull { return nil }
        guard let pairs = reply.pairs else { throw RedisModuleKeyReply.invalid("vector set info") }
        func field(_ name: String) -> RedisValue? { pairs.first { $0.key.string == name }?.value }
        let projection = RedisModuleKeyReply.int(field("projection-input-dim"))
        return RedisVectorSetInfo(quantizationName: field("quant-type")?.string ?? "", dimension: RedisModuleKeyReply.int(field("vector-dim")) ?? 0,
                                  projectionInputDimension: projection == 0 ? nil : projection, size: RedisModuleKeyReply.int(field("size")) ?? 0,
                                  maxLevel: RedisModuleKeyReply.int(field("max-level")), hnswM: RedisModuleKeyReply.int(field("hnsw-m")),
                                  attributesCount: RedisModuleKeyReply.int(field("attributes-count")), uid: field("vset-uid")?.int,
                                  maxNodeUID: field("hnsw-max-node-uid")?.int, fields: pairs)
    }

    // MARK: Elements

    /// Whether the server lists elements in order (`VRANGE`, Redis 8.4 and later), from `COMMAND INFO`; when `COMMAND`
    /// is refused, from the server’s version. Servers without it list a random sample instead.
    public func hasRange() async -> Bool {
        do {
            let reply = try await session.send(RedisCommand("COMMAND", "INFO", "VRANGE"), database: database)
            return !(reply.elements?.first?.isNull ?? true)
        } catch {
            return session.server.version >= RedisVersion(8, 4)
        }
    }

    /// One page of elements in byte order after `cursor` (`VRANGE key (cursor + count`), with their attributes
    /// (`VGETATTR` for each, pipelined, when `withAttributes`). A server without `VRANGE` answers with a random sample
    /// (`VRANDMEMBER key count`) marked `isSample`, which has no next page.
    public func elements(of key: RedisKey, after cursor: Data? = nil, count: Int = RedisVectorSets.pageSize,
                         withAttributes: Bool = true) async throws -> RedisVectorSetPage {
        let start = cursor.map { RedisArgument(Data("(".utf8) + $0) } ?? "-"
        var names: [Data]
        var isSample = false
        do {
            names = try Self.names(try await send(RedisCommand("VRANGE", RedisArgument(key.bytes), start, "+", RedisArgument(count))))
        } catch RedisVectorSetError.unavailable {
            // No VRANGE (servers before it); a server without VRANDMEMBER either has no vector sets, which this throws.
            names = try Self.names(try await send(RedisCommand("VRANDMEMBER", RedisArgument(key.bytes), RedisArgument(count))))
            isSample = true
        }
        var elements = names.map { RedisVectorSetElement(name: $0) }
        if withAttributes, !elements.isEmpty {
            let replies = try await session.pipeline(names.map { RedisCommand("VGETATTR", RedisArgument(key.bytes), RedisArgument($0)) }, database: database)
            for (index, reply) in replies.enumerated() where index < elements.count {
                elements[index].attributes = reply.error == nil ? reply.data : nil
            }
        }
        let next = !isSample && names.count >= count ? names.last : nil
        return RedisVectorSetPage(elements: elements, nextCursor: next, isSample: isSample)
    }

    /// An element’s vector, scaled back to the numbers it was added with as closely as its quantization allows
    /// (`VEMB`); nil when there’s no such element.
    public func vector(of element: Data, in key: RedisKey) async throws -> [Double]? {
        let reply = try await send(RedisCommand("VEMB", RedisArgument(key.bytes), RedisArgument(element)))
        if reply.isNull { return nil }
        guard let values = reply.elements else { throw RedisModuleKeyReply.invalid("vector") }
        return try values.map { try RedisModuleKeyReply.required($0.double, "vector value") }
    }

    /// An element’s vector as stored (`VEMB … RAW`): the quantization, the bytes, the norm and, for `int8`, the range;
    /// nil when there’s no such element.
    public func rawVector(of element: Data, in key: RedisKey) async throws -> RedisVectorSetRawVector? {
        let reply = try await send(RedisCommand("VEMB", RedisArgument(key.bytes), RedisArgument(element), "RAW"))
        if reply.isNull { return nil }
        guard let parts = reply.elements, parts.count >= 3 else { throw RedisModuleKeyReply.invalid("raw vector") }
        return RedisVectorSetRawVector(quantization: parts[0].string ?? "", data: try RedisModuleKeyReply.required(parts[1].data, "vector bytes"),
                                       norm: try RedisModuleKeyReply.required(parts[2].double, "norm"),
                                       range: parts.count > 3 ? parts[3].double : nil)
    }

    /// An element’s attributes (`VGETATTR`); nil when it has none, or there’s no such element.
    public func attributes(of element: Data, in key: RedisKey) async throws -> Data? {
        try await send(RedisCommand("VGETATTR", RedisArgument(key.bytes), RedisArgument(element))).data
    }

    /// Sets an element’s attributes (`VSETATTR`), usually a JSON object; nil or empty removes them. False when there’s
    /// no such element.
    @discardableResult
    public func setAttributes(_ attributes: String?, of element: Data, in key: RedisKey) async throws -> Bool {
        let reply = try await send(RedisCommand("VSETATTR", RedisArgument(key.bytes), RedisArgument(element), RedisArgument(attributes ?? "")))
        return reply.bool ?? ((reply.int ?? 0) > 0)
    }

    // MARK: Similarity

    /// The elements most similar to an element or a vector (`VSIM`), most similar first, with scores and attributes as
    /// the query asks. On Redis 8.0.0 to 8.0.2, which can’t send attributes with results, they’re read with `VGETATTR`
    /// in one more round trip.
    public func similar(in key: RedisKey, _ query: RedisVectorSetQuery) async throws -> [RedisVectorSetMatch] {
        let inlineAttributes = query.withAttributes && session.server.version >= RedisVersion(8, 0, 3)
        let command = try Self.similarityCommand(key, query, inlineAttributes: inlineAttributes)
        var matches = try Self.matches(try await send(command), scores: query.withScores, attributes: inlineAttributes)
        if query.withAttributes, !inlineAttributes, !matches.isEmpty {
            let replies = try await session.pipeline(matches.map { RedisCommand("VGETATTR", RedisArgument(key.bytes), RedisArgument($0.element)) },
                                                     database: database)
            for (index, reply) in replies.enumerated() where index < matches.count { matches[index].attributes = reply.data }
        }
        return matches
    }

    /// `VSIM key (ELE name | VALUES n … | FP32 blob) [WITHSCORES] [WITHATTRIBS] [COUNT n] [EF n] [FILTER expr] [FILTER-EF n]
    /// [TRUTH] [NOTHREAD]`, after checking the query.
    static func similarityCommand(_ key: RedisKey, _ query: RedisVectorSetQuery, inlineAttributes: Bool) throws -> RedisCommand {
        guard (1...RedisVectorSetQuery.maximumCount).contains(query.count) else {
            throw RedisVectorSetError.invalidQuery("The number of results must be from 1 to 1,000.")
        }
        var arguments: [RedisArgument] = [RedisArgument(key.bytes)]
        switch query.target {
        case .element(let name): arguments += ["ELE", RedisArgument(name)]
        case .vector(let vector):
            if let problem = vector.problem { throw problem }
            arguments += vector.arguments
        }
        if query.withScores { arguments.append("WITHSCORES") }
        if inlineAttributes { arguments.append("WITHATTRIBS") }
        arguments += ["COUNT", RedisArgument(query.count)]
        if let ef = query.explorationFactor {
            guard ef > 0 else { throw RedisVectorSetError.invalidQuery("The exploration factor must be at least 1.") }
            arguments += ["EF", RedisArgument(ef)]
        }
        if let filter = query.filter?.trimmingCharacters(in: .whitespacesAndNewlines), !filter.isEmpty {
            guard filter.count <= RedisVectorSetQuery.maximumFilterLength else {
                throw RedisVectorSetError.invalidQuery("A filter can be at most 2,048 characters long.")
            }
            arguments += ["FILTER", RedisArgument(filter)]
        }
        if let ef = query.filterExplorationFactor {
            guard ef > 0 else { throw RedisVectorSetError.invalidQuery("The filter’s exploration factor must be at least 1.") }
            arguments += ["FILTER-EF", RedisArgument(ef)]
        }
        if query.exact { arguments.append("TRUTH") }
        if query.noThread { arguments.append("NOTHREAD") }
        return RedisCommand("VSIM", arguments: arguments)
    }

    /// A `VSIM` reply: in RESP2 a flat list of names, each followed by its score and attributes when asked for; in RESP3
    /// a list of names, or a map from each name to its score, its attributes, or both.
    static func matches(_ reply: RedisValue, scores: Bool, attributes: Bool) throws -> [RedisVectorSetMatch] {
        func attributesData(_ value: RedisValue) -> Data? { value.isNull ? nil : value.data }
        if case .map(let pairs) = reply {
            return try pairs.map { pair in
                let element = try RedisModuleKeyReply.required(pair.key.data, "element")
                switch (scores, attributes) {
                case (true, true):
                    let parts = pair.value.elements ?? []
                    return RedisVectorSetMatch(element: element, score: parts.first?.double, attributes: parts.count > 1 ? attributesData(parts[1]) : nil)
                case (true, false): return RedisVectorSetMatch(element: element, score: pair.value.double)
                case (false, true): return RedisVectorSetMatch(element: element, attributes: attributesData(pair.value))
                case (false, false): return RedisVectorSetMatch(element: element)
                }
            }
        }
        guard let items = reply.elements else { throw RedisModuleKeyReply.invalid("similar elements") }
        let stride = 1 + (scores ? 1 : 0) + (attributes ? 1 : 0)
        guard items.count.isMultiple(of: stride) else { throw RedisModuleKeyReply.invalid("similar elements") }
        return try Swift.stride(from: 0, to: items.count, by: stride).map { index in
            RedisVectorSetMatch(element: try RedisModuleKeyReply.required(items[index].data, "element"),
                                score: scores ? items[index + 1].double : nil,
                                attributes: attributes ? attributesData(items[index + stride - 1]) : nil)
        }
    }

    // MARK: Adding and removing

    /// Adds an element, or changes its vector and attributes when it’s there (`VADD`); true when it was added.
    @discardableResult
    public func add(_ element: RedisVectorSetNewElement, to key: RedisKey, options: RedisVectorSetAddOptions = RedisVectorSetAddOptions()) async throws -> Bool {
        try await add([element], to: key, options: options)[0]
    }

    /// Adds elements (`VADD` for each, pipelined), after checking every vector has the same dimension; for each, true
    /// when it was added and false when it was there and changed. The server refuses to add to a set with a
    /// quantization, link count or projection other than the set’s own, so when the set exists, what `options` leaves
    /// out is read from it first (`VINFO`, one more round trip), and vectors of the wrong dimension are refused before
    /// they’re sent. A refused `VADD` throws (those before it are added).
    @discardableResult
    public func add(_ elements: [RedisVectorSetNewElement], to key: RedisKey,
                    options: RedisVectorSetAddOptions = RedisVectorSetAddOptions()) async throws -> [Bool] {
        guard !elements.isEmpty else { return [] }
        var options = options
        if let info = try await info(of: key) {
            options = Self.options(options, matching: info)
            let expected = info.projectionInputDimension ?? info.dimension
            if let found = elements.first(where: { $0.vector.dimension != expected })?.vector.dimension, expected > 0 {
                throw RedisVectorSetError.dimensionMismatch(expected: expected, found: found)
            }
        }
        return try await addWithoutLookup(elements, to: key, options: options)
    }

    /// The options to add to an existing set with: those given, and the set’s own quantization, links and projection
    /// where they’re left out.
    static func options(_ options: RedisVectorSetAddOptions, matching info: RedisVectorSetInfo) -> RedisVectorSetAddOptions {
        var options = options
        if options.quantization == nil { options.quantization = info.quantization }
        if options.maxLinks == nil { options.maxLinks = info.hnswM }
        if options.reduceTo == nil, info.projectionInputDimension != nil { options.reduceTo = info.dimension }
        return options
    }

    private func addWithoutLookup(_ elements: [RedisVectorSetNewElement], to key: RedisKey, options: RedisVectorSetAddOptions) async throws -> [Bool] {
        let commands = try Self.addCommands(key, elements, options: options)
        let replies = try await session.pipeline(commands, database: database)
        guard replies.count == commands.count else { throw RedisModuleKeyReply.invalid("replies") }
        return try replies.map { reply in
            if let error = reply.error { throw RedisModuleKeyReply.isUnknownCommand(error) ? RedisVectorSetError.unavailable : error }
            return reply.bool ?? ((reply.int ?? 0) > 0)
        }
    }

    /// `VADD key [REDUCE n] (VALUES n … | FP32 blob) element [CAS] [NOQUANT | Q8 | BIN] [EF n] [SETATTR json] [M n]` for each.
    static func addCommands(_ key: RedisKey, _ elements: [RedisVectorSetNewElement], options: RedisVectorSetAddOptions) throws -> [RedisCommand] {
        let dimension = elements[0].vector.dimension
        return try elements.map { element in
            if let problem = element.vector.problem { throw problem }
            guard element.vector.dimension == dimension else {
                throw RedisVectorSetError.dimensionMismatch(expected: dimension, found: element.vector.dimension)
            }
            var arguments: [RedisArgument] = [RedisArgument(key.bytes)]
            if let reduceTo = options.reduceTo {
                guard reduceTo > 0, reduceTo < dimension else {
                    throw RedisVectorSetError.invalidVector("Vectors can only be reduced to fewer dimensions than they have, and at least 1.")
                }
                arguments += ["REDUCE", RedisArgument(reduceTo)]
            }
            arguments += element.vector.arguments
            arguments.append(RedisArgument(element.name))
            if options.checkAndSet { arguments.append("CAS") }
            if let quantization = options.quantization { arguments.append(RedisArgument(quantization.option)) }
            if let ef = options.explorationFactor { arguments += ["EF", RedisArgument(ef)] }
            if let attributes = element.attributes, !attributes.isEmpty { arguments += ["SETATTR", RedisArgument(attributes)] }
            if let links = options.maxLinks { arguments += ["M", RedisArgument(links)] }
            return RedisCommand("VADD", arguments: arguments)
        }
    }

    /// Removes elements (`VREM` for each), then checks whether the key still exists, in one round trip. Redis deletes a
    /// vector set when its last element goes.
    @discardableResult
    public func remove(_ elements: [Data], from key: RedisKey) async throws -> RedisVectorSetRemoval {
        guard !elements.isEmpty else { return RedisVectorSetRemoval(removed: 0, keyDeleted: false) }
        do {
            let result = try await RedisModuleKeyWrites.removing(elements.map { RedisCommand("VREM", RedisArgument(key.bytes), RedisArgument($0)) },
                                                                 key: key, session: session, database: database)
            let removed = result.replies.filter { $0.bool ?? (($0.int ?? 0) > 0) }.count
            return RedisVectorSetRemoval(removed: removed, keyDeleted: result.keyDeleted)
        } catch where RedisModuleKeyReply.isUnknownCommand(error) {
            throw RedisVectorSetError.unavailable
        }
    }

    /// Makes a vector set with its first elements (`VADD` for each, then `EXPIRE` when there’s a time to live),
    /// refusing a name that’s taken (`EXISTS` first). The first vector sets the dimension, and the options the set’s
    /// quantization, projection and links. A failed `EXPIRE` is reported in the result, since the key was made either
    /// way.
    public func create(_ key: RedisKey, elements: [RedisVectorSetNewElement], options: RedisVectorSetAddOptions = RedisVectorSetAddOptions(),
                       ttl: Int? = nil) async throws -> RedisVectorSetCreation {
        guard !elements.isEmpty else { throw RedisVectorSetError.noElements }
        if let problem = RedisModuleKeyWrites.ttlProblem(ttl) { throw RedisVectorSetError.invalidTTL(problem) }
        _ = try Self.addCommands(key, elements, options: options)
        if try await RedisModuleKeyWrites.exists(key, session: session, database: database) { throw RedisVectorSetError.keyExists(key) }
        let added = try await addWithoutLookup(elements, to: key, options: options).filter { $0 }.count
        return RedisVectorSetCreation(added: added, expiryError: await RedisModuleKeyWrites.applyTTL(ttl, to: key, session: session, database: database))
    }

    // MARK: Helpers

    /// A list of element names.
    static func names(_ reply: RedisValue) throws -> [Data] {
        if reply.isNull { return [] }
        if let single = reply.data { return [single] }
        guard let items = reply.elements else { throw RedisModuleKeyReply.invalid("elements") }
        return try items.map { try RedisModuleKeyReply.required($0.data, "element") }
    }

    /// Sends a command, turning “unknown command” into `RedisVectorSetError.unavailable`.
    private func send(_ command: RedisCommand) async throws -> RedisValue {
        do {
            return try await session.send(command, database: database)
        } catch where RedisModuleKeyReply.isUnknownCommand(error) {
            throw RedisVectorSetError.unavailable
        }
    }
}
