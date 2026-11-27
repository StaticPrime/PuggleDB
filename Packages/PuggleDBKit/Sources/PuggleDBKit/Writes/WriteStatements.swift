/// How a write is sent: every write carries a `comment` and a `maxTimeMS`, and uses the
/// server's default write concern.
public struct WriteOptions: Hashable, Sendable {
    /// Ordered writes stop at the first failing statement; unordered ones try every statement.
    /// Ignored by the namespace commands, which have no statements.
    public var ordered: Bool
    /// Skips the collection's validator, for documents that were valid when they were exported.
    public var bypassDocumentValidation: Bool
    public var maxTimeMS: Int
    public var comment: String

    public init(
        ordered: Bool = true,
        bypassDocumentValidation: Bool = false,
        maxTimeMS: Int = CommandBuilder.defaultWriteMaxTimeMS,
        comment: String = CommandBuilder.defaultComment
    ) {
        self.ordered = ordered
        self.bypassDocumentValidation = bypassDocumentValidation
        self.maxTimeMS = maxTimeMS
        self.comment = comment
    }
}

/// What an update statement does to the documents its filter matches.
public enum UpdateSpec: Hashable, Sendable {
    /// Replaces the whole document with this one (an edited document, or an import that replaces by `_id`).
    case replacement(EncodedDocument)
    /// Update operators: `{ $set: { … } }`.
    case operators(BSONDocument)
    /// An aggregation pipeline of update stages: `[{ $set: … }]`.
    case pipeline([BSONDocument])
}

/// One statement of an `update` command.
public struct UpdateStatement: Hashable, Sendable {
    public var filter: BSONDocument
    public var update: UpdateSpec
    /// Every match, not just the first. Never with a replacement.
    public var multi: Bool
    /// Inserts the document when nothing matches.
    public var upsert: Bool

    public init(filter: BSONDocument, update: UpdateSpec, multi: Bool = false, upsert: Bool = false) {
        self.filter = filter
        self.update = update
        self.multi = multi
        self.upsert = upsert
    }

    /// Refuses a statement the server would read differently from what was meant. A
    /// document of plain fields given as operators would replace each matched document whole.
    public func validate() throws(DatabaseError) {
        switch update {
        case .replacement:
            guard !multi else {
                throw .invalidWrite(message: "A replacement can update only one document. Use update operators such as $set to change many.")
            }
        case .operators(let operators):
            guard !operators.isEmpty else {
                throw .invalidWrite(message: "The update has no operators. Add one such as $set.")
            }
            if let plain = operators.keys.first(where: { !$0.hasPrefix("$") }) {
                throw .invalidWrite(
                    message: "The update’s field “\(plain)” isn’t an operator. Use operators such as $set, or the whole document would be replaced."
                )
            }
        case .pipeline(let stages):
            guard !stages.isEmpty else {
                throw .invalidWrite(message: "The update pipeline has no stages.")
            }
        }
    }
}

/// One statement of a `delete` command.
public struct DeleteStatement: Hashable, Sendable {
    public enum Limit: Hashable, Sendable {
        /// The first match only.
        case one
        /// Every match.
        case all
    }

    public var filter: BSONDocument
    public var limit: Limit

    public init(filter: BSONDocument, limit: Limit) {
        self.filter = filter
        self.limit = limit
    }
}
