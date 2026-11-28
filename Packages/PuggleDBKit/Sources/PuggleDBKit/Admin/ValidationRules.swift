import Foundation

/// A collection's validation rules: the validator documents must pass, and how strictly and loudly it's applied.
public struct ValidationRules: Hashable, Sendable {
    public enum Level: String, Hashable, Sendable, CaseIterable {
        /// No validation.
        case off
        /// Every insert and update.
        case strict
        /// Inserts, and updates of documents that already pass.
        case moderate
    }

    public enum Action: String, Hashable, Sendable, CaseIterable {
        /// A document that fails is refused.
        case error
        /// A document that fails is written, and the server logs a warning.
        case warn
    }

    /// A query document, often `{ $jsonSchema: { … } }`. Empty: no rules.
    public var validator: BSONDocument
    public var level: Level
    public var action: Action
    /// A level or action this type doesn't know (a later server's), as the collection had it. It reads as the closest
    /// one (strict, error), and `collMod` sends it back while that's still chosen, so saving other changes never
    /// replaces it.
    var unknownLevel: String?
    var unknownAction: String?

    public init(validator: BSONDocument = [:], level: Level = .strict, action: Action = .error) {
        self.validator = validator
        self.level = level
        self.action = action
    }

    /// A collection's rules, from its `listCollections` options (`validator`, `validationLevel`,
    /// `validationAction`). Absent ones are the server's defaults: no validator, strict, error. A level or action this
    /// type doesn't know reads as strict or error, the closest, and is kept (see `collMod`).
    public init(options: BSONDocument) {
        let levelName = options["validationLevel"]?.stringValue
        let actionName = options["validationAction"]?.stringValue
        self.init(
            validator: options["validator"]?.documentValue ?? [:],
            level: levelName.flatMap(Level.init(rawValue:)) ?? .strict,
            action: actionName.flatMap(Action.init(rawValue:)) ?? .error
        )
        unknownLevel = levelName.flatMap { Level(rawValue: $0) == nil ? $0 : nil }
        unknownAction = actionName.flatMap { Action(rawValue: $0) == nil ? $0 : nil }
    }

    /// The `collMod` that gives a collection these rules (an empty validator takes its rules away). It always sends
    /// the level and action too, so the collection ends up with exactly these rules; a level or action the collection
    /// had that this type doesn't know is sent as it was while the one it reads as is still chosen.
    public func collMod(_ collection: String) -> BSONDocument {
        [
            "collMod": .string(collection),
            "validator": .document(validator),
            "validationLevel": .string(level == .strict ? unknownLevel ?? level.rawValue : level.rawValue),
            "validationAction": .string(action == .error ? unknownAction ?? action.rawValue : action.rawValue),
        ]
    }

    /// A filter matching the documents that don't pass the validator: `{ $nor: [ <validator> ] }`.
    public var failingFilter: BSONDocument {
        ["$nor": .array([.document(validator)])]
    }

    /// A validator to start from: a `$jsonSchema` with a required field and two typed properties.
    public static var template: BSONDocument {
        [
            "$jsonSchema": .document([
                "bsonType": .string("object"),
                "required": .array([.string("name")]),
                "properties": .document([
                    "name": .document([
                        "bsonType": .string("string"),
                        "description": .string("Required, and text."),
                    ]),
                    "createdAt": .document([
                        "bsonType": .string("date"),
                        "description": .string("A date, when there is one."),
                    ]),
                ]),
            ]),
        ]
    }
}

extension MongoSession {
    /// Gives a collection these rules (`collMod`). Needs the `collMod` action; refused on a read-only connection.
    public func setValidationRules(_ rules: ValidationRules, on namespace: CollectionNamespace) async throws {
        _ = try await runCommand(rules.collMod(namespace.collection), on: namespace.database)
    }

    /// How many of a collection's documents don't pass the rules' validator, counted with `failingFilter` (none
    /// without a validator). The count stops after `CommandBuilder.countMaxTimeMS`, like any count.
    public func countDocumentsFailing(_ rules: ValidationRules, in namespace: CollectionNamespace) async throws -> Int {
        guard !rules.validator.isEmpty else { return 0 }
        return try await count(of: namespace, spec: QuerySpec(filter: rules.failingFilter))
    }
}

/// A `$jsonSchema` validator to start from, made from a sample of a collection's documents.
public enum JSONSchemaGenerator {
    /// Describes the documents: each field's BSON types (with the fields of embedded documents and of arrays of
    /// documents, nested), and as `required` the fields every document has.
    ///
    /// A field's `bsonType` is one alias ("string", "int", "objectId"…) or, when documents differ, every alias seen,
    /// in the order first seen. An embedded document's fields nest under `properties`, with `required` naming those in
    /// every one of its documents; an array's elements are described by `items`, its documents' fields nesting the
    /// same way. Fields keep the order they're first seen in. The schema accepts every document it was made from.
    public static func schema(for documents: [BSONDocument]) -> BSONDocument {
        var shape = ObjectShape()
        for document in documents { shape.add(document) }
        return ["$jsonSchema": .document(shape.schema(objects: documents.count))]
    }

    /// What the values seen at one place have in common: their types, and for documents and arrays what's in them.
    private struct ValueShape {
        /// Type aliases in the order first seen.
        var types: [String] = []
        var object: ObjectShape?
        /// How many of the values were documents, for their `required`.
        var objects = 0
        var items: Box?

        mutating func add(_ value: BSONValue) {
            let alias = value.type.queryAlias
            if !types.contains(alias) { types.append(alias) }
            switch value {
            case .document(let document):
                objects += 1
                var shape = object ?? ObjectShape()
                shape.add(document)
                object = shape
            case .array(let elements):
                var shape = items?.shape ?? ValueShape()
                for element in elements { shape.add(element) }
                items = Box(shape)
            default:
                break
            }
        }

        func schema() -> BSONDocument {
            var schema: BSONDocument = ["bsonType": types.count == 1 ? .string(types[0]) : .array(types.map(BSONValue.string))]
            if let object { schema.append(contentsOf: object.members(objects: objects)) }
            if let items, !items.shape.types.isEmpty { schema.append("items", .document(items.shape.schema())) }
            return schema
        }
    }

    /// An array's elements' shape, boxed so a shape can hold its own kind.
    private final class Box {
        let shape: ValueShape

        init(_ shape: ValueShape) {
            self.shape = shape
        }
    }

    /// The fields of the documents seen at one place, in the order first seen, and how many documents had each.
    private struct ObjectShape {
        var names: [String] = []
        var fields: [String: ValueShape] = [:]
        var counts: [String: Int] = [:]

        mutating func add(_ document: BSONDocument) {
            var seen: Set<String> = []
            for element in document where seen.insert(element.key).inserted {
                if fields[element.key] == nil { names.append(element.key) }
                fields[element.key, default: ValueShape()].add(element.value)
                counts[element.key, default: 0] += 1
            }
        }

        /// `bsonType: "object"`, then `required` (when some fields are in all `objects` documents) and `properties`.
        func schema(objects: Int) -> BSONDocument {
            var schema: BSONDocument = ["bsonType": .string("object")]
            schema.append(contentsOf: members(objects: objects))
            return schema
        }

        /// `required` and `properties`, without the type.
        func members(objects: Int) -> BSONDocument {
            var members = BSONDocument()
            let required = names.filter { counts[$0] == objects && objects > 0 }
            if !required.isEmpty { members.append("required", .array(required.map(BSONValue.string))) }
            if !names.isEmpty {
                members.append("properties", .document(BSONDocument(elements: names.compactMap { name in
                    fields[name].map { BSONElement(key: name, value: .document($0.schema())) }
                })))
            }
            return members
        }
    }
}

private extension BSONDocument {
    /// An embedded document's `required` and `properties`, after the value's own `bsonType`.
    mutating func append(contentsOf shape: BSONDocument) {
        for element in shape { append(element.key, element.value) }
    }
}

