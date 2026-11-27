/// How deep a document may nest: MongoDB's own limit, shared by the BSON reader and the
/// shell-syntax parser, so any document the app shows can be typed back.
public enum BSONNesting {
    /// Levels of documents and arrays, counting the outer document as level 1. A code-with-scope
    /// value's scope is a level, as a subdocument is; values written as constructors or Extended
    /// JSON wrappers (`NumberLong(1)`, `{"$numberLong": "1"}`) aren't.
    public static let maxLevels = 100

    /// A cursor reply holds its documents three levels down (the reply, `cursor`, then
    /// `firstBatch` or `nextBatch`), so a reply may nest that much deeper than its documents.
    public static let maxReplyLevels = maxLevels + 3

    /// A command may hold a document three levels down (an update statement: the command,
    /// `updates`, the statement, then its `u`), so a command may nest that much deeper.
    public static let maxCommandLevels = maxLevels + 3
}
