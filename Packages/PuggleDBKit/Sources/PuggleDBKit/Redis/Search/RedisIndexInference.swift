import Foundation

// MARK: Guessing fields from data

/// A field the data suggests, with what it was guessed from.
public struct RedisIndexFieldSuggestion: Hashable, Sendable, Identifiable {
    /// The field as it would be indexed (a vector’s dimensions come from the data).
    public var field: RedisIndexField
    /// A few of the values seen, as text (a vector’s first numbers and how many it has).
    public var samples: [String]
    /// Whether it’s chosen at first.
    public var isSelected: Bool
    /// Something worth knowing about the guess.
    public var note: String?

    public var id: String { field.identifier }

    public init(field: RedisIndexField, samples: [String], isSelected: Bool = true, note: String? = nil) {
        self.field = field
        self.samples = samples
        self.isSelected = isSelected
        self.note = note
    }
}

/// A field the data has that can’t be indexed as it is, and why.
public struct RedisIndexSkippedField: Hashable, Sendable, Identifiable {
    /// The hash field or JSON path.
    public var identifier: String
    /// Why it can’t be indexed, as a sentence.
    public var reason: String

    public var id: String { identifier }

    public init(identifier: String, reason: String) {
        self.identifier = identifier
        self.reason = reason
    }
}

/// The fields keys of one prefix suggest for a new index: a type for each hash field or JSON path, guessed from
/// sample values, and the fields that can’t be indexed as they are.
public struct RedisIndexInference: Hashable, Sendable {
    /// Whether the keys are hashes or JSON documents.
    public var keyType: RedisIndexKeyType
    /// The prefix a new index would read.
    public var prefix: String
    /// The keys the guesses come from.
    public var sampledKeys: [RedisKey]
    /// The fields that can be indexed, in the order first seen.
    public var suggestions: [RedisIndexFieldSuggestion]
    /// The fields that can’t be indexed as they are.
    public var skipped: [RedisIndexSkippedField]

    public init(keyType: RedisIndexKeyType, prefix: String, sampledKeys: [RedisKey] = [], suggestions: [RedisIndexFieldSuggestion] = [],
                skipped: [RedisIndexSkippedField] = []) {
        self.keyType = keyType
        self.prefix = prefix
        self.sampledKeys = sampledKeys
        self.suggestions = suggestions
        self.skipped = skipped
    }

    /// An index definition with the chosen fields, reading the prefix.
    public func definition(name: String) -> RedisIndexDefinition {
        RedisIndexDefinition(name: name, keyType: keyType, prefixes: prefix.isEmpty ? [] : [prefix],
                             fields: suggestions.filter(\.isSelected).map(\.field))
    }

    // MARK: Guessing

    /// The fields hashes suggest. A value that isn’t text, whose length is a whole number of FLOAT32s (at least two),
    /// is a vector with that many dimensions (FLOAT64 when its numbers only make sense that way); `"longitude,latitude"`
    /// is GEO; WKT (`POINT(…)`, `POLYGON(…)`) is GEOSHAPE; numbers are NUMERIC; long or many-word text is TEXT;
    /// comma-separated lists are TAG; other short text is TEXT when the field’s name says it holds names or prose
    /// (`name`, `title`, `bio`…) and TAG otherwise.
    public static func hashes(_ samples: [[(field: Data, value: Data)]], keys: [RedisKey] = [], prefix: String = "") -> RedisIndexInference {
        var order: [String] = []
        var values: [String: [Data]] = [:]
        for hash in samples {
            for (field, value) in hash {
                let name = String(decoding: field, as: UTF8.self)
                if values[name] == nil { order.append(name) }
                values[name, default: []].append(value)
            }
        }
        var inference = RedisIndexInference(keyType: .hash, prefix: prefix, sampledKeys: keys)
        for name in order {
            let data = values[name] ?? []
            switch classifyHash(data, name: name) {
            case .field(let type, let vector, let note):
                var field = RedisIndexField(identifier: name, type: type, vector: vector)
                if type == .tag, data.contains(where: { String(decoding: $0, as: UTF8.self).contains(";") }), !data.contains(where: { String(decoding: $0, as: UTF8.self).contains(",") }) {
                    field.separator = ";"
                }
                inference.suggestions.append(RedisIndexFieldSuggestion(field: field, samples: sampleTexts(data, vector: vector), note: note))
            case .skip(let reason):
                inference.skipped.append(RedisIndexSkippedField(identifier: name, reason: reason))
            }
        }
        return inference
    }

    /// The fields JSON documents suggest, at their JSONPaths (`$.shelter.city`; nested objects to four levels):
    /// numbers are NUMERIC, booleans TAG, strings as in hashes (but numbers written as text stay text, since JSON
    /// NUMERIC fields need real numbers), arrays of strings TAG (`$.tags[*]`), arrays of two or more numbers VECTOR
    /// with that many dimensions. Each field’s name is its last path part, made unique.
    public static func json(_ documents: [Data], keys: [RedisKey] = [], prefix: String = "") -> RedisIndexInference {
        var order: [String] = []
        var values: [String: [Any]] = [:]
        func visit(_ value: Any, path: String, depth: Int) {
            if let object = value as? [String: Any] {
                guard depth < 4 else { return }
                for key in object.keys.sorted() { visit(object[key] as Any, path: path + component(key), depth: depth + 1) }
                return
            }
            if let array = value as? [Any], array.contains(where: { $0 is [String: Any] }) {
                guard depth < 4 else { return }
                for element in array {
                    guard let object = element as? [String: Any] else { continue }
                    for key in object.keys.sorted() {
                        let inner = object[key] as Any
                        if inner is [Any] || inner is [String: Any] { continue }
                        let itemPath = path + "[*]" + component(key)
                        if values[itemPath] == nil { order.append(itemPath) }
                        values[itemPath, default: []].append(inner)
                    }
                }
                return
            }
            if values[path] == nil { order.append(path) }
            values[path, default: []].append(value)
        }
        for document in documents {
            guard var object = try? JSONSerialization.jsonObject(with: document, options: [.fragmentsAllowed]) else { continue }
            if let outer = object as? [Any], outer.count == 1, outer[0] is [String: Any] { object = outer[0] }
            guard object is [String: Any] else { continue }
            visit(object, path: "$", depth: 0)
        }
        var inference = RedisIndexInference(keyType: .json, prefix: prefix, sampledKeys: keys)
        var usedNames: Set<String> = []
        for path in order {
            let seen = values[path] ?? []
            switch classifyJSON(seen, name: path) {
            case .field(let type, let vector, let note):
                let identifier = type == .tag && seen.contains(where: { $0 is [Any] }) ? path + "[*]" : path
                var field = RedisIndexField(identifier: identifier, alias: uniqueName(for: path, used: &usedNames), type: type, vector: vector)
                if field.alias == field.identifier { field.alias = nil }
                inference.suggestions.append(RedisIndexFieldSuggestion(field: field, samples: sampleTexts(seen, vector: vector), note: note))
            case .skip(let reason):
                inference.skipped.append(RedisIndexSkippedField(identifier: path, reason: reason))
            }
        }
        return inference
    }

    /// A path part: `.name`, or `["odd key"]` for a key that isn’t a plain name.
    private static func component(_ key: String) -> String {
        let plain = !key.isEmpty && key.unicodeScalars.allSatisfy { ($0.value < 0x80 && CharacterSet.alphanumerics.contains($0)) || $0 == "_" }
            && !(key.first?.isNumber ?? true)
        return plain ? "." + key : "[\"" + key.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"]"
    }

    /// A field name for a path: its last part (letters, digits and underscores), or the last two joined when that’s
    /// taken, or with a number.
    private static func uniqueName(for path: String, used: inout Set<String>) -> String {
        let parts = path.split(whereSeparator: { ".[]\"$*".contains($0) }).map { part in
            String(part.unicodeScalars.map { ($0.value < 0x80 && CharacterSet.alphanumerics.contains($0)) || $0 == "_" ? Character($0) : "_" })
        }.filter { !$0.isEmpty }
        var name = parts.last ?? "field"
        if used.contains(name), parts.count >= 2 { name = parts.suffix(2).joined(separator: "_") }
        var candidate = name
        var number = 2
        while used.contains(candidate) {
            candidate = "\(name)_\(number)"
            number += 1
        }
        used.insert(candidate)
        return candidate
    }

    private enum Guess {
        case field(RedisIndexFieldType, RedisIndexVectorOptions?, String?)
        case skip(String)
    }

    private static func classifyHash(_ values: [Data], name: String) -> Guess {
        let texts = values.map { String(data: $0, encoding: .utf8) }
        let binary = zip(values, texts).filter { data, text in
            text == nil || text!.unicodeScalars.contains { $0.value < 0x20 && $0 != "\n" && $0 != "\r" && $0 != "\t" }
        }.map(\.0)
        if !binary.isEmpty {
            guard binary.count == values.count else { return .skip("Some values are binary and some text, so no one type fits.") }
            if let vector = vectorOptions(binary) { return .field(.vector, vector, nil) }
            return .skip("The values are binary but not vectors of FLOAT32 or FLOAT64 numbers.")
        }
        let strings = texts.compactMap { $0 }.filter { !$0.isEmpty }
        guard !strings.isEmpty else { return .skip("Every sampled value is empty.") }
        if strings.allSatisfy({ RedisGeo.coordinates($0) != nil && $0.contains(",") }) { return .field(.geo, nil, nil) }
        if strings.allSatisfy(isWKT) { return .field(.geoShape, nil, nil) }
        if strings.allSatisfy({ Double($0.trimmingCharacters(in: .whitespaces)).map(\.isFinite) ?? false }) { return .field(.numeric, nil, nil) }
        if strings.allSatisfy({ RedisQueryBuilderVectorEncoding.numbers(in: $0).map { $0.count >= 2 } ?? false }) && strings.allSatisfy({ $0.hasPrefix("[") }) {
            return .skip("The values look like vectors written as text; a hash’s vectors must be stored as binary FLOAT32 numbers to be indexed.")
        }
        return .field(textOrTag(strings, name: name), nil, nil)
    }

    private static func classifyJSON(_ values: [Any], name: String) -> Guess {
        let present = values.filter { !($0 is NSNull) }
        guard !present.isEmpty else { return .skip("Every sampled value is null.") }
        if present.allSatisfy(isBoolean) { return .field(.tag, nil, nil) }
        if present.allSatisfy({ ($0 as? NSNumber).map { !isBoolean($0) } ?? false }) { return .field(.numeric, nil, nil) }
        if present.allSatisfy({ $0 is String }) {
            let strings = present.compactMap { $0 as? String }.filter { !$0.isEmpty }
            guard !strings.isEmpty else { return .skip("Every sampled value is empty.") }
            if strings.allSatisfy({ RedisGeo.coordinates($0) != nil && $0.contains(",") }) { return .field(.geo, nil, nil) }
            if strings.allSatisfy(isWKT) { return .field(.geoShape, nil, nil) }
            return .field(textOrTag(strings, name: name), nil, nil)
        }
        if present.allSatisfy({ $0 is [Any] }) {
            let arrays = present.compactMap { $0 as? [Any] }
            if arrays.allSatisfy({ array in !array.isEmpty && array.allSatisfy { ($0 as? NSNumber).map { !isBoolean($0) } ?? false } }) {
                let counts = Set(arrays.map(\.count))
                guard counts.count == 1, let count = counts.first, count >= 2 else {
                    return .skip("The arrays of numbers have different lengths, so they can’t be one vector field.")
                }
                return .field(.vector, RedisIndexVectorOptions(algorithm: .flat, dataType: .float32, dimensions: count, distanceMetric: .cosine), nil)
            }
            if arrays.allSatisfy({ $0.allSatisfy { $0 is String } }) { return .field(.tag, nil, nil) }
            return .skip("The arrays hold more than one kind of value.")
        }
        return .skip("The values have more than one type.")
    }

    /// Words in a field’s name that say it holds prose or names to search by word.
    private static let textNameHints = ["name", "title", "description", "summary", "story", "bio", "text", "comment", "note", "message", "content",
                                        "body", "headline", "label", "review", "about"]

    /// TEXT for long or many-word values, TAG for comma-separated lists; otherwise TEXT when the field’s name says it
    /// holds names or prose (`name`, `title`, `description`, `bio`…) and TAG for the rest (categories, codes, IDs).
    private static func textOrTag(_ strings: [String], name: String) -> RedisIndexFieldType {
        let words = strings.map { $0.split(whereSeparator: { $0.isWhitespace }).count }
        if strings.contains(where: { $0.count > 50 }) || words.contains(where: { $0 >= 5 }) { return .text }
        if strings.contains(where: { $0.contains(",") }) { return .tag }
        let lower = name.lowercased()
        return textNameHints.contains { lower.contains($0) } ? .text : .tag
    }

    private static func isWKT(_ text: String) -> Bool {
        let upper = text.trimmingCharacters(in: .whitespaces).uppercased()
        return (upper.hasPrefix("POINT") || upper.hasPrefix("POLYGON")) && upper.contains("(") && upper.hasSuffix(")")
    }

    private static func isBoolean(_ value: Any) -> Bool {
        guard let number = value as? NSNumber else { return false }
        return CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    /// Vector options for binary values: FLOAT32 with bytes ÷ 4 dimensions when every value is that long and reads
    /// as plausible numbers, else FLOAT64 with bytes ÷ 8 when that reads better.
    private static func vectorOptions(_ values: [Data]) -> RedisIndexVectorOptions? {
        let lengths = Set(values.map(\.count))
        guard lengths.count == 1, let length = lengths.first, length >= 8 else { return nil }
        func plausible(_ type: RedisIndexVectorType) -> Bool {
            guard length.isMultiple(of: type.byteCount) else { return false }
            return values.allSatisfy { data in
                guard let numbers = RedisQueryBuilderVectorEncoding.decode(data, as: type) else { return false }
                return numbers.allSatisfy { $0.isFinite && abs($0) < 1e9 && ($0 == 0 || abs($0) > 1e-30) }
            }
        }
        if plausible(.float32) {
            return RedisIndexVectorOptions(algorithm: .flat, dataType: .float32, dimensions: length / 4, distanceMetric: .cosine)
        }
        if plausible(.float64) {
            return RedisIndexVectorOptions(algorithm: .flat, dataType: .float64, dimensions: length / 8, distanceMetric: .cosine)
        }
        return nil
    }

    /// Up to three distinct values as text.
    private static func sampleTexts(_ values: [Any], vector: RedisIndexVectorOptions?) -> [String] {
        var seen: [String] = []
        for value in values {
            let text: String
            if let vector, let data = value as? Data, let numbers = RedisQueryBuilderVectorEncoding.decode(data, as: vector.dataType) {
                text = vectorText(numbers)
            } else if let array = value as? [Any], vector != nil {
                text = vectorText(array.compactMap { ($0 as? NSNumber)?.doubleValue })
            } else if let data = value as? Data {
                text = String(decoding: data, as: UTF8.self)
            } else if let string = value as? String {
                text = string
            } else if isBoolean(value), let number = value as? NSNumber {
                text = number.boolValue ? "true" : "false"
            } else if let array = value as? [Any] {
                text = array.map { "\($0)" }.joined(separator: ", ")
            } else {
                text = "\(value)"
            }
            let short = text.count > 80 ? String(text.prefix(79)) + "…" : text
            if !seen.contains(short) { seen.append(short) }
            if seen.count == 3 { break }
        }
        return seen
    }

    private static func vectorText(_ numbers: [Double]) -> String {
        let shown = numbers.prefix(4).map { RedisArgument.text($0) }.joined(separator: ", ")
        return "[\(shown)\(numbers.count > 4 ? ", …" : "")] (\(numbers.count) numbers)"
    }
}

// MARK: Sampling keys

extension RedisIndexes {
    /// The fields keys with a prefix suggest, from up to `sampleSize` of them (hashes or JSON documents) found with
    /// `SCAN … TYPE` on every primary, in database 0. A hash’s fields are read whole (`HGETALL`) when it has at most
    /// 1,000 of them, else its first 500 (`HSCAN`); a document is read with `JSON.GET key $`.
    public static func inferFields(prefix: String, keyType: RedisIndexKeyType, sampleSize: Int = 20,
                                   session: any RedisSession) async throws -> RedisIndexInference {
        let keys = try await sampleKeys(prefix: prefix, keyType: keyType, limit: max(1, sampleSize), session: session)
        return try await inferFields(keys: keys, prefix: prefix, keyType: keyType, session: session)
    }

    /// The fields some keys suggest (for “Make searchable”, the key that was chosen), for an index reading `prefix`.
    public static func inferFields(keys: [RedisKey], prefix: String, keyType: RedisIndexKeyType, session: any RedisSession) async throws -> RedisIndexInference {
        guard !keys.isEmpty else { return RedisIndexInference(keyType: keyType, prefix: prefix) }
        switch keyType {
        case .hash:
            let lengths = try await session.pipeline(keys.map { RedisCommand("HLEN", RedisArgument($0.bytes)) }, database: database)
            let reads = zip(keys, lengths).map { key, length in
                (length.int ?? 0) <= 1000 ? RedisCommand("HGETALL", RedisArgument(key.bytes))
                    : RedisCommand("HSCAN", RedisArgument(key.bytes), "0", "COUNT", "500")
            }
            let replies = try await session.pipeline(reads, database: database)
            let hashes: [[(field: Data, value: Data)]] = replies.map { reply in
                let body = reply.elements.flatMap { $0.count == 2 && $0[1].elements != nil ? $0[1] : nil } ?? reply
                return RedisSearchField.list(body).compactMap { field in field.data.map { (field: field.name, value: $0) } }
            }
            return RedisIndexInference.hashes(hashes, keys: keys, prefix: prefix)
        case .json:
            let replies = try await session.pipeline(keys.map { RedisCommand("JSON.GET", RedisArgument($0.bytes), "$") }, database: database)
            return RedisIndexInference.json(replies.compactMap(\.data), keys: keys, prefix: prefix)
        }
    }

    /// Up to `limit` keys with the prefix and type, found with `SCAN` on each primary (a bounded number of rounds, so a
    /// big database isn’t walked end to end).
    static func sampleKeys(prefix: String, keyType: RedisIndexKeyType, limit: Int, session: any RedisSession) async throws -> [RedisKey] {
        let pattern = RedisSearchSyntax.scanPattern(forPrefix: prefix)
        let typeFilter = session.server.capabilities.scanType
        var keys: [RedisKey] = []
        for node in await session.primaries {
            var cursor = "0"
            var rounds = 0
            repeat {
                var arguments: [RedisArgument] = [RedisArgument(cursor), "MATCH", RedisArgument(pattern), "COUNT", "1000"]
                if typeFilter { arguments += ["TYPE", RedisArgument(keyType.keyType.rawValue)] }
                let reply = try await session.send(RedisCommand("SCAN", arguments: arguments), database: database, on: node)
                guard let parts = reply.elements, parts.count == 2 else { break }
                cursor = parts[0].string ?? "0"
                var found = (parts[1].elements ?? []).compactMap(\.data).map(RedisKey.init)
                if !typeFilter, !found.isEmpty {
                    let types = try await session.pipeline(found.map { RedisCommand("TYPE", RedisArgument($0.bytes)) }, database: database, on: node)
                    found = zip(found, types).filter { $0.1.string == keyType.keyType.rawValue }.map(\.0)
                }
                keys += found.prefix(limit - keys.count)
                rounds += 1
            } while cursor != "0" && keys.count < limit && rounds < 50
            if keys.count >= limit { break }
        }
        return keys
    }
}
