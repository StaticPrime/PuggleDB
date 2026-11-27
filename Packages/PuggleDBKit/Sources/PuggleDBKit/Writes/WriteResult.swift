/// What a write did. A write's per-statement failures arrive inside a successful reply, so
/// they're part of the result rather than a thrown error.
public struct WriteResult: Hashable, Sendable {
    /// A document an upsert inserted: its statement's index in the caller's input, and its `_id`.
    public struct Upsert: Hashable, Sendable {
        public var index: Int
        public var id: BSONValue

        public init(index: Int, id: BSONValue) {
            self.index = index
            self.id = id
        }
    }

    public var inserted: Int
    /// Documents an update's filters matched, not counting upserts.
    public var matched: Int
    /// Matched documents the update changed (a replacement with the same contents changes none).
    public var modified: Int
    public var deleted: Int
    public var upserted: [Upsert]
    public var writeErrors: [WriteError]
    /// The write was made but not acknowledged as the write concern asked.
    public var writeConcernError: ServerError?

    public init(
        inserted: Int = 0,
        matched: Int = 0,
        modified: Int = 0,
        deleted: Int = 0,
        upserted: [Upsert] = [],
        writeErrors: [WriteError] = [],
        writeConcernError: ServerError? = nil
    ) {
        self.inserted = inserted
        self.matched = matched
        self.modified = modified
        self.deleted = deleted
        self.upserted = upserted
        self.writeErrors = writeErrors
        self.writeConcernError = writeConcernError
    }

    /// Adds one part of a split write, whose indexes count from `offset` in the caller's input.
    public mutating func absorb(_ part: WriteResult, offset: Int) {
        inserted += part.inserted
        matched += part.matched
        modified += part.modified
        deleted += part.deleted
        upserted += part.upserted.map { Upsert(index: $0.index + offset, id: $0.id) }
        writeErrors += part.writeErrors.map { error in
            var shifted = error
            shifted.index += offset
            return shifted
        }
        writeConcernError = writeConcernError ?? part.writeConcernError
    }
}

/// One statement the server refused, at its index in the caller's input.
public struct WriteError: Hashable, Sendable {
    /// The server's duplicate-key error.
    public static let duplicateKeyCode = 11000

    public var index: Int
    public var error: ServerError
    /// The unique index's key, which servers since 4.4 send with a duplicate-key error.
    public var keyPattern: BSONDocument?

    public init(index: Int, error: ServerError, keyPattern: BSONDocument?) {
        self.index = index
        self.error = error
        self.keyPattern = keyPattern
    }

    /// A duplicate key on the `_id` index only. A
    /// duplicate on any other unique index is a real failure. Without a key pattern, the message
    /// names the index instead.
    public var isDuplicateID: Bool {
        guard error.code == Self.duplicateKeyCode else { return false }
        if let keyPattern { return keyPattern.keys == ["_id"] }
        return error.message.contains(" index: _id_ ")
    }
}
