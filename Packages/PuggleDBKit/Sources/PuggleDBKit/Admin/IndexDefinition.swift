import Foundation

/// An index as the Add Index and Edit Index sheets edit it: its fields and options, read from a `listIndexes` entry
/// and written as a `createIndexes` entry.
public struct IndexDefinition: Hashable, Sendable {
    /// How a field is indexed.
    public enum Kind: String, Hashable, Sendable, CaseIterable {
        case ascending
        case descending
        case text
        case twoDSphere = "2dsphere"
        case twoD = "2d"
        case hashed
        /// Every field, or every field under a path: the field's path is `$**` or `path.$**`.
        case wildcard

        /// "Ascending (1)", "Descending (-1)", "Text", "2dsphere", "2d", "Hashed", "Wildcard".
        public var displayName: String {
            switch self {
            case .ascending: "Ascending (1)"
            case .descending: "Descending (-1)"
            case .text: "Text"
            case .twoDSphere: "2dsphere"
            case .twoD: "2d"
            case .hashed: "Hashed"
            case .wildcard: "Wildcard"
            }
        }
    }

    public struct Field: Hashable, Sendable, Identifiable {
        public var id: UUID
        /// A field path ("address.city"); for a wildcard, `$**` or `path.$**`. A wildcard indexed in descending order
        /// (`{ "$**": -1 }`) reads as `descending` with its wildcard path, so it's written back the same way.
        public var path: String
        public var kind: Kind

        public init(id: UUID = UUID(), path: String, kind: Kind = .ascending) {
            self.id = id
            self.path = path
            self.kind = kind
        }
    }

    /// The index's name; empty for the name MongoDB would give it (`generatedName`).
    public var name: String
    /// The key pattern, in order.
    public var fields: [Field]
    public var isUnique: Bool
    public var isSparse: Bool
    public var isHidden: Bool
    /// A TTL index: documents are deleted this many seconds after the date in its (single) field.
    public var expireAfterSeconds: Int?
    /// A partial index: only documents matching this filter are indexed.
    public var partialFilterExpression: BSONDocument?
    /// `{ locale: "en", strength: 2, … }`. Nil: the collection's default for a new index; for one read from a listing,
    /// the simple collation, which the server never lists (see `document`).
    public var collation: BSONDocument?
    /// Text indexes: each field's weight (`{ title: 10, body: 1 }`), the default language, the field naming a
    /// document's own language, and the text index version.
    public var weights: BSONDocument?
    public var defaultLanguage: String?
    public var languageOverride: String?
    public var textIndexVersion: Int?
    /// 2d indexes: the range of coordinates, and the geohash's precision in bits.
    public var min: Double?
    public var max: Double?
    public var bits: Int?
    /// 2dsphere indexes: the version.
    public var sphereIndexVersion: Int?
    /// Wildcard indexes: the fields included or excluded (`{ "address": 1 }`).
    public var wildcardProjection: BSONDocument?
    /// The options this type doesn't edit (`storageEngine`, `clustered`, …), kept as they were, so editing an index
    /// never loses them. `v`, `ns` and `background` aren't kept: the server sets them, or no longer uses them.
    public var otherOptions: BSONDocument
    /// Key values of a kind this type doesn't know (a later server's), by field: such a field reads as ascending,
    /// is written back as it was while it stays ascending, and `problems` says it can't be edited.
    var unknownKinds: [UUID: BSONValue] = [:]
    /// Read from a listing without a collation: the index compares strings simply, whatever the collection's default,
    /// so it's written back with the simple collation rather than none.
    var isListedSimple = false

    public init(fields: [Field] = [], name: String = "") {
        self.name = name
        self.fields = fields
        isUnique = false
        isSparse = false
        isHidden = false
        otherOptions = [:]
    }

    /// An index from its `listIndexes` entry. A text index's fields come from its `weights`, in their place among the
    /// key's other fields (`{ a: 1, _fts: "text", _ftsx: 1 }`); key values of any numeric type are ascending when
    /// positive and descending when negative. The name is kept empty when it's the generated one, so it follows the
    /// fields as they're edited.
    public init(document: BSONDocument) {
        self.init()
        let key = document["key"]?.documentValue ?? [:]
        let textWeights = document["weights"]?.documentValue ?? [:]
        var fields: [Field] = []
        var sawText = false
        for element in key {
            if element.key == "_fts", element.value == .string("text") {
                sawText = true
                fields += textWeights.map { Field(path: $0.key, kind: .text) }
                continue
            }
            if element.key == "_ftsx", sawText { continue }
            if let kind = Self.kind(of: element.value, path: element.key) {
                fields.append(Field(path: element.key, kind: kind))
            } else {
                let field = Field(path: element.key)
                unknownKinds[field.id] = element.value
                fields.append(field)
            }
        }
        self.fields = fields
        for element in document {
            let value = element.value
            switch element.key {
            case "v", "ns", "background", "key", "name":
                continue
            case "unique": isUnique = value.isTruthyQueryFlag
            case "sparse": isSparse = value.isTruthyQueryFlag
            case "hidden": isHidden = value.isTruthyQueryFlag
            case "expireAfterSeconds" where Self.integer(value) != nil: expireAfterSeconds = Self.integer(value)
            case "partialFilterExpression" where value.documentValue != nil: partialFilterExpression = value.documentValue
            case "collation" where value.documentValue != nil: collation = value.documentValue
            case "weights" where value.documentValue != nil: weights = value.documentValue
            case "default_language" where value.stringValue != nil: defaultLanguage = value.stringValue
            case "language_override" where value.stringValue != nil: languageOverride = value.stringValue
            case "textIndexVersion" where Self.integer(value) != nil: textIndexVersion = Self.integer(value)
            case "min" where value.isNumber: min = NumericValue(value)?.doubleValue
            case "max" where value.isNumber: max = NumericValue(value)?.doubleValue
            case "bits" where Self.integer(value) != nil: bits = Self.integer(value)
            case "2dsphereIndexVersion" where Self.integer(value) != nil: sphereIndexVersion = Self.integer(value)
            case "wildcardProjection" where value.documentValue != nil: wildcardProjection = value.documentValue
            default: otherOptions.append(element.key, value)
            }
        }
        let listedName = document["name"]?.stringValue ?? ""
        name = listedName == generatedName ? "" : listedName
        isListedSimple = collation == nil
    }

    /// The `createIndexes` entry: `key`, `name` (the generated one when `name` is empty) and the options set. A text
    /// index lists its fields with "text", and its weights only for its own fields and only when one isn't 1;
    /// options of a kind the index doesn't have (weights without text fields, a 2d range without a 2d field) are left
    /// out. An index read from a listing without a collation is written with `{ locale: "simple" }`: on a collection
    /// with a default collation, leaving it out would give the rebuilt index that collation instead (making a unique
    /// index case-insensitive, say, or a text index impossible), and the server accepts the simple collation for every
    /// kind of index and lists it as none again.
    public var document: BSONDocument {
        var key = BSONDocument()
        for field in fields { key.append(field.path, keyValue(field)) }
        var document: BSONDocument = ["key": .document(key), "name": .string(effectiveName)]
        if isUnique { document.append("unique", .bool(true)) }
        if isSparse { document.append("sparse", .bool(true)) }
        if isHidden { document.append("hidden", .bool(true)) }
        if let expireAfterSeconds { document.append("expireAfterSeconds", .integer(expireAfterSeconds)) }
        if let partialFilterExpression { document.append("partialFilterExpression", .document(partialFilterExpression)) }
        if let collation {
            document.append("collation", .document(collation))
        } else if isListedSimple {
            document.append("collation", .document(["locale": .string("simple")]))
        }
        let textPaths = fields.filter { $0.kind == .text }.map(\.path)
        if !textPaths.isEmpty {
            let own = BSONDocument(elements: (weights ?? [:]).filter { textPaths.contains($0.key) })
            if own.contains(where: { !$0.value.isEquivalent(to: .int32(1)) }) { document.append("weights", .document(own)) }
            if let defaultLanguage { document.append("default_language", .string(defaultLanguage)) }
            if let languageOverride { document.append("language_override", .string(languageOverride)) }
            if let textIndexVersion { document.append("textIndexVersion", .integer(textIndexVersion)) }
        }
        if fields.contains(where: { $0.kind == .twoD }) {
            if let min { document.append("min", Self.number(min)) }
            if let max { document.append("max", Self.number(max)) }
            if let bits { document.append("bits", .integer(bits)) }
        }
        if fields.contains(where: { $0.kind == .twoDSphere }), let sphereIndexVersion {
            document.append("2dsphereIndexVersion", .integer(sphereIndexVersion))
        }
        if fields.contains(where: isWildcard), let wildcardProjection {
            document.append("wildcardProjection", .document(wildcardProjection))
        }
        for element in otherOptions where document[element.key] == nil {
            document.append(element.key, element.value)
        }
        return document
    }

    /// The name MongoDB gives an index of these fields: "lastName_1_firstName_-1", "title_text", "location_2dsphere",
    /// "$**_1".
    public var generatedName: String {
        fields.map { field in
            let token: String = switch keyValue(field) {
            case .string(let kind): kind
            case .int32(let number): String(number)
            case .int64(let number): String(number)
            case .double(let number) where number == number.rounded() && abs(number) < 1e15: String(Int64(number))
            case .double(let number): String(number)
            case .decimal128(let number): number.description
            case let value: ShellSyntax.format(value)
            }
            return field.path + "_" + token
        }.joined(separator: "_")
    }

    public var effectiveName: String { name.isEmpty ? generatedName : name }

    /// What would make the server refuse it, in sentences, before it's sent: no fields, an empty field, a field twice,
    /// a TTL on more than one field, a unique hashed index, a text index's fields not together…
    ///
    /// The rules are MongoDB 8.0's: a field path can't be empty, have an empty part or a part starting with `$`
    /// (but a wildcard's own `$**`); a TTL needs exactly one field that isn't `_id` or a wildcard, and 0 to
    /// 2,147,483,647 seconds; an index mixes at most one of text, 2d, 2dsphere, hashed and wildcard fields; one field
    /// at most may be hashed, 2d or a wildcard; hashed and wildcard indexes can't be unique, and wildcard ones can't
    /// be sparse; text fields sit next to each other; a 2d field comes first, with a range that has room and 1 to 32
    /// bits; text and 2d indexes take no collation; a wildcard projection needs `$**`, and on an index with other
    /// fields it needs one; an index on `_id` alone can't be hidden, unique, sparse or a TTL; partial indexes can't be
    /// sparse; and the name `_id_` is the `_id` index's. A clustered index can't be changed at all.
    public var problems: [String] {
        if otherOptions["clustered"]?.isTruthyQueryFlag == true {
            return ["A clustered index can’t be changed: it’s how the collection keeps its documents in order."]
        }
        var problems: [String] = []
        if fields.isEmpty { problems.append("Add at least one field.") }
        for field in fields {
            if let problem = Self.pathProblem(field) { problems.append(problem) }
            if let raw = unknownKinds[field.id], field.kind == .ascending {
                problems.append("“\(field.path)” is indexed as \(ServerText.value(raw)), which PuggleDB can’t edit.")
            }
        }
        var seen: Set<String> = []
        for path in fields.map(\.path) where !seen.insert(path).inserted && !path.isEmpty {
            problems.append("“\(path)” is in the index twice.")
        }
        let wildcards = fields.filter(isWildcard)
        let special = Self.specialKinds(in: fields, wildcards: !wildcards.isEmpty)
        if special.count > 1 {
            problems.append("An index can’t mix \(Self.list(special)) fields.")
        }
        let isIDAlone = fields.count == 1 && fields[0].path == "_id" && [.ascending, .descending].contains(fields[0].kind)
        if let expireAfterSeconds {
            if fields.count > 1 {
                problems.append("A TTL index has exactly one field.")
            } else if isIDAlone {
                problems.append("The _id field can’t have a TTL.")
            } else if !wildcards.isEmpty {
                problems.append("A wildcard index can’t have a TTL.")
            }
            if !(0...2_147_483_647).contains(expireAfterSeconds) {
                problems.append("A TTL is 0 to 2,147,483,647 seconds.")
            }
        }
        if isIDAlone {
            if isHidden { problems.append("An index on _id alone can’t be hidden.") }
            if isUnique { problems.append("An index on _id alone can’t be marked unique: _id is unique already.") }
            if isSparse { problems.append("An index on _id alone can’t be sparse.") }
        }
        if effectiveName == "_id_", !(isIDAlone && fields[0].kind == .ascending) {
            problems.append("The name _id_ belongs to the _id index.")
        }
        let hashed = fields.filter { $0.kind == .hashed }
        if hashed.count > 1 { problems.append("Only one field can be hashed.") }
        if !hashed.isEmpty, isUnique { problems.append("A hashed index can’t be unique.") }
        if wildcards.count > 1 { problems.append("Only one field can be a wildcard.") }
        if !wildcards.isEmpty {
            if isUnique { problems.append("A wildcard index can’t be unique.") }
            if isSparse { problems.append("A wildcard index can’t be sparse.") }
        }
        if let wildcardProjection {
            if wildcards.isEmpty || wildcards.contains(where: { $0.path != "$**" }) {
                problems.append("A wildcard projection needs the wildcard field $**, which covers every field.")
            } else {
                let others = fields.filter { !isWildcard($0) }.map(\.path)
                for path in wildcardProjection.keys where path != "_id" {
                    for other in others where Self.overlaps(path, other) {
                        problems.append("“\(other)” is both a field of the index and in its wildcard projection.")
                    }
                }
            }
        } else if wildcards.contains(where: { $0.path == "$**" }), fields.count > 1 {
            problems.append("A wildcard index on every field ($**) with other fields needs a wildcard projection.")
        }
        let textPositions = fields.indices.filter { fields[$0].kind == .text }
        if let first = textPositions.first, let last = textPositions.last, last - first + 1 != textPositions.count {
            problems.append("A text index’s text fields must be next to each other.")
        }
        let twoD = fields.indices.filter { fields[$0].kind == .twoD }
        if twoD.count > 1 { problems.append("Only one field can be 2d.") }
        if let first = twoD.first {
            if first != 0 { problems.append("A 2d field must be the index’s first field.") }
            if (min ?? -180) >= (max ?? 180) { problems.append("A 2d index’s minimum must be less than its maximum.") }
            if let bits, !(1...32).contains(bits) { problems.append("A 2d index’s precision is 1 to 32 bits.") }
        }
        if let collation, collation["locale"] != .string("simple") {
            if !textPositions.isEmpty { problems.append("A text index can’t have a collation.") }
            if !twoD.isEmpty { problems.append("A 2d index can’t have a collation.") }
        }
        if partialFilterExpression != nil, isSparse { problems.append("An index can’t be both partial and sparse.") }
        return problems
    }

    /// "Single field", "Compound", "Text", "2dsphere", "2d", "Hashed", "Wildcard", or "Clustered" for a clustered
    /// collection's index.
    public var typeDescription: String {
        if otherOptions["clustered"]?.isTruthyQueryFlag == true { return "Clustered" }
        for field in fields where field.kind == .ascending {
            if case .string(let kind)? = unknownKinds[field.id] { return kind }
        }
        if fields.contains(where: { $0.kind == .text }) { return "Text" }
        if fields.contains(where: isWildcard) { return "Wildcard" }
        if fields.contains(where: { $0.kind == .twoDSphere }) { return "2dsphere" }
        if fields.contains(where: { $0.kind == .twoD }) { return "2d" }
        if fields.contains(where: { $0.kind == .hashed }) { return "Hashed" }
        return fields.count > 1 ? "Compound" : "Single field"
    }

    /// Its properties, for the Index Manager's Properties column: "unique", "sparse", "TTL 1 hour", "partial",
    /// "hidden", "collation fr". A TTL reads in the largest unit that divides it: "TTL 30 days", "TTL 90 seconds".
    public var properties: [String] {
        var properties: [String] = []
        if isUnique { properties.append("unique") }
        if isSparse { properties.append("sparse") }
        if let expireAfterSeconds { properties.append("TTL " + Self.duration(expireAfterSeconds)) }
        if partialFilterExpression != nil { properties.append("partial") }
        if isHidden { properties.append("hidden") }
        if let collation { properties.append("collation " + (collation["locale"]?.stringValue ?? "custom")) }
        return properties
    }

    /// What editing an index takes.
    public enum Change: Hashable, Sendable {
        case none
        /// Only Hidden changed: `collMod` hides or shows it, without rebuilding.
        case hidden(Bool)
        /// Only a TTL's seconds changed: `collMod` sets them.
        case expireAfterSeconds(Int)
        /// Anything else: the index is dropped and made again.
        case rebuild
    }

    /// Compares the `createIndexes` entries the two would send (so an empty name equals the generated one, and only
    /// what reaches the server counts): `hidden` alone, or a TTL's seconds alone when both have a TTL, can change in
    /// place; anything else, both of those together included, needs a rebuild.
    public static func change(from old: IndexDefinition, to new: IndexDefinition) -> Change {
        var oldBase = old.document
        var newBase = new.document
        for key in ["hidden", "expireAfterSeconds"] {
            oldBase[key] = nil
            newBase[key] = nil
        }
        guard oldBase == newBase else { return .rebuild }
        let hiddenChanged = old.isHidden != new.isHidden
        let expiryChanged = old.expireAfterSeconds != new.expireAfterSeconds
        switch (hiddenChanged, expiryChanged) {
        case (false, false):
            return .none
        case (true, false):
            return .hidden(new.isHidden)
        case (false, true):
            guard old.expireAfterSeconds != nil, let seconds = new.expireAfterSeconds else { return .rebuild }
            return .expireAfterSeconds(seconds)
        case (true, true):
            return .rebuild
        }
    }

    // MARK: Helpers

    /// What a field's key value is in `createIndexes`: 1, -1 (as Int32) or the kind's name.
    private func keyValue(_ field: Field) -> BSONValue {
        if let raw = unknownKinds[field.id], field.kind == .ascending { return raw }
        return switch field.kind {
        case .ascending, .wildcard: .int32(1)
        case .descending: .int32(-1)
        case .text, .twoDSphere, .twoD, .hashed: .string(field.kind.rawValue)
        }
    }

    /// A wildcard field: one marked so, or one whose path is a wildcard's, in either order (but not one of a kind this
    /// type doesn't know).
    private func isWildcard(_ field: Field) -> Bool {
        if field.kind == .ascending, unknownKinds[field.id] != nil { return false }
        return field.kind == .wildcard || (Self.isWildcardPath(field.path) && (field.kind == .ascending || field.kind == .descending))
    }

    static func isWildcardPath(_ path: String) -> Bool {
        path == "$**" || path.hasSuffix(".$**")
    }

    private static func kind(of value: BSONValue, path: String) -> Kind? {
        switch value {
        case .string(let name):
            return Kind(rawValue: name).flatMap { [.text, .twoDSphere, .twoD, .hashed].contains($0) ? $0 : nil }
        case .int32, .int64, .double, .decimal128:
            guard let number = NumericValue(value) else { return nil }
            switch NumericValue.compare(number, .integer(0)) {
            case .orderedDescending: return isWildcardPath(path) ? .wildcard : .ascending
            case .orderedAscending: return .descending
            case .orderedSame: return nil
            }
        default:
            return nil
        }
    }

    private static func integer(_ value: BSONValue) -> Int? {
        if let integer = value.exactInteger { return integer }
        guard value.isNumber, let number = NumericValue(value), let truncated = QueryMatcher.truncatedInteger(number) else { return nil }
        return Int(exactly: truncated)
    }

    /// A whole number as an integer, as the shell sends it; anything else as a Double.
    private static func number(_ value: Double) -> BSONValue {
        if value == value.rounded(), abs(value) < 2_147_483_648 { return .int32(Int32(value)) }
        return .double(value)
    }

    private static func pathProblem(_ field: Field) -> String? {
        let path = field.path
        if path.isEmpty { return "A field has no name." }
        let parts = path.split(separator: ".", omittingEmptySubsequences: false)
        if parts.contains(where: \.isEmpty) { return "“\(path)” has an empty part between its dots." }
        for (index, part) in parts.enumerated() where part.hasPrefix("$") && !(part == "$**" && index == parts.count - 1) {
            return "“\(path)”: names in an index’s field paths can’t start with $."
        }
        let wildcardPath = isWildcardPath(path)
        switch field.kind {
        case .wildcard where !wildcardPath:
            return "A wildcard field’s path is $** or ends in .$** (“address.$**”)."
        case .text where wildcardPath && path != "$**", .hashed where wildcardPath, .twoD where wildcardPath, .twoDSphere where wildcardPath:
            return "“\(path)” can only be a wildcard field\(path == "$**" ? " or a text field" : "")."
        default:
            return nil
        }
    }

    /// The kinds an index can have only one of, among its fields.
    private static func specialKinds(in fields: [Field], wildcards: Bool) -> [String] {
        var kinds: [String] = []
        if fields.contains(where: { $0.kind == .text }) { kinds.append("text") }
        if fields.contains(where: { $0.kind == .twoD }) { kinds.append("2d") }
        if fields.contains(where: { $0.kind == .twoDSphere }) { kinds.append("2dsphere") }
        if fields.contains(where: { $0.kind == .hashed }) { kinds.append("hashed") }
        if wildcards { kinds.append("wildcard") }
        return kinds
    }

    /// "a and b", "a, b and c".
    private static func list(_ names: [String]) -> String {
        guard names.count > 1, let last = names.last else { return names.first ?? "" }
        return names.dropLast().joined(separator: ", ") + " and " + last
    }

    /// Whether one dotted path is the other or lies inside it.
    private static func overlaps(_ lhs: String, _ rhs: String) -> Bool {
        lhs == rhs || lhs.hasPrefix(rhs + ".") || rhs.hasPrefix(lhs + ".")
    }

    /// "1 hour", "30 days", "90 seconds": the largest unit that divides the seconds.
    static func duration(_ seconds: Int) -> String {
        let units: [(size: Int, name: String)] = [(86_400, "day"), (3_600, "hour"), (60, "minute")]
        for unit in units where seconds != 0 && seconds % unit.size == 0 {
            let count = seconds / unit.size
            return "\(count) \(unit.name)\(count == 1 ? "" : "s")"
        }
        return "\(seconds) second\(seconds == 1 ? "" : "s")"
    }
}

/// An index's size and how often it's been used, for the Index Manager.
public struct IndexStatistics: Hashable, Sendable {
    public var name: String
    /// Bytes on disk.
    public var size: Int64?
    /// Operations that used it since `since` (the server's start, or the index's creation).
    public var operations: Int64?
    public var since: Date?
    /// Still being built.
    public var isBuilding: Bool

    public init(name: String, size: Int64? = nil, operations: Int64? = nil, since: Date? = nil, isBuilding: Bool = false) {
        self.name = name
        self.size = size
        self.operations = operations
        self.since = since
        self.isBuilding = isBuilding
    }
}

extension MongoSession {
    /// A collection's indexes' sizes and usage, by name. What the user may not read is left nil, without failing:
    /// sizes come from `collStats` (or `$collStats`, where `collStats` is refused or missing), usage from
    /// `$indexStats`, each needing its own privilege (`collStats`, `indexStats`). A sharded collection's usage adds up
    /// its shards'. Other refusals throw.
    public func indexStatistics(of namespace: CollectionNamespace) async throws -> [String: IndexStatistics] {
        let sizes = try await indexSizes(of: namespace)
        let usage = try await indexUsage(of: namespace)
        var statistics: [String: IndexStatistics] = [:]
        for name in Set((sizes ?? [:]).keys).union((usage ?? [:]).keys) {
            var entry = usage?[name] ?? IndexStatistics(name: name)
            entry.size = sizes?[name]
            statistics[name] = entry
        }
        return statistics
    }

    /// Hides an index from the query planner, or shows it again (`collMod`). A hidden index is still kept up to date
    /// and still enforces unique and TTL.
    public func setIndexHidden(_ name: String, hidden: Bool, on namespace: CollectionNamespace) async throws {
        let index: BSONDocument = ["name": .string(name), "hidden": .bool(hidden)]
        _ = try await runCommand(["collMod": .string(namespace.collection), "index": .document(index)], on: namespace.database)
    }

    /// Changes a TTL index's seconds (`collMod`).
    public func setIndexExpiry(_ name: String, seconds: Int, on namespace: CollectionNamespace) async throws {
        let index: BSONDocument = ["name": .string(name), "expireAfterSeconds": .integer(seconds)]
        _ = try await runCommand(["collMod": .string(namespace.collection), "index": .document(index)], on: namespace.database)
    }

    // MARK: Statistics' parts

    /// Refusals that mean the user may not read a part, or the server can't give it: Unauthorized, CommandNotFound
    /// and an unknown pipeline stage.
    private static func isUnavailable(_ error: any Error) -> Bool {
        guard let code = (error as? DatabaseError)?.serverCode else { return false }
        return [DatabaseError.unauthorizedCode, ErrorMapping.commandNotFoundCode, 40324].contains(code)
    }

    private func indexSizes(of namespace: CollectionNamespace) async throws -> [String: Int64]? {
        do {
            let reply = try await runCommand(CommandBuilder.collStats(namespace.collection), on: namespace.database)
            return Self.sizes(reply["indexSizes"])
        } catch where Self.isUnavailable(error) {
            do {
                let stages: [BSONDocument] = [["$collStats": .document(["storageStats": .document([:])])]]
                let documents = try await drainedAggregate(stages, on: namespace)
                var sizes: [String: Int64] = [:]
                // One document per shard on a sharded collection.
                for document in documents {
                    for (name, size) in Self.sizes(document["storageStats"]?.documentValue?["indexSizes"]) { sizes[name, default: 0] += size }
                }
                return sizes
            } catch let error as DatabaseError where error.serverCode == ErrorMapping.namespaceNotFoundCode {
                return [:]
            } catch where Self.isUnavailable(error) {
                return nil
            }
        }
    }

    private func indexUsage(of namespace: CollectionNamespace) async throws -> [String: IndexStatistics]? {
        let documents: [BSONDocument]
        do {
            documents = try await drainedAggregate([["$indexStats": .document([:])]], on: namespace)
        } catch where Self.isUnavailable(error) {
            return nil
        }
        var usage: [String: IndexStatistics] = [:]
        for document in documents {
            guard let name = document["name"]?.stringValue else { continue }
            let accesses = document["accesses"]?.documentValue
            var entry = usage[name] ?? IndexStatistics(name: name, operations: 0)
            entry.operations = (entry.operations ?? 0) + Int64(accesses?["ops"]?.exactInteger ?? 0)
            if case .date(let since)? = accesses?["since"] { entry.since = entry.since.map { Swift.min($0, since.date) } ?? since.date }
            if document["building"]?.flag == true { entry.isBuilding = true }
            usage[name] = entry
        }
        return usage
    }

    private static func sizes(_ value: BSONValue?) -> [String: Int64] {
        var sizes: [String: Int64] = [:]
        for element in value?.documentValue ?? [:] {
            if let size = element.value.exactInteger { sizes[element.key] = Int64(size) }
        }
        return sizes
    }

    /// Every document of an aggregation on the collection, for the short statistics pipelines.
    private func drainedAggregate(_ pipeline: [BSONDocument], on namespace: CollectionNamespace) async throws -> [BSONDocument] {
        let command = CommandBuilder.aggregate(namespace.collection, pipeline: pipeline, maxTimeMS: CommandBuilder.metadataMaxTimeMS)
        let cursor = try await openCursor(command, on: namespace.database)
        var documents = cursor.firstBatch
        do {
            while !cursor.isExhausted { documents += try await cursor.nextBatch() }
        } catch {
            await cursor.close()
            throw error
        }
        return documents
    }
}
