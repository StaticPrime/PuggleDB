/// The document shapes Extended JSON reserves for typed values: `{ $oid: "…" }`,
/// `{ $numberLong: "…" }` and so on. The parser reads a document of one of these shapes as that
/// type, or refuses it as a malformed one, so a stored document of the same shape (MongoDB 5.0+
/// stores `$`-prefixed field names) can't come back from its text. One list serves the parser
/// and `ShellSyntax.hasAmbiguousText(_:)`, so the two can't drift apart.
enum ExtendedJSONWrapper {
    /// A document holding any of these keys is read as a type wrapper, or refused as a malformed one.
    static let keys: Set<String> = [
        "$oid", "$symbol", "$numberInt", "$numberLong", "$numberDouble", "$numberDecimal", "$binary", "$uuid",
        "$code", "$scope", "$timestamp", "$regularExpression", "$dbPointer", "$date", "$minKey", "$maxKey", "$undefined",
    ]

    static func hasWrapperKey(_ document: BSONDocument) -> Bool {
        document.contains { keys.contains($0.key) }
    }

    /// Exactly `$regex` and `$options`, both strings: Extended JSON v1's regex, which
    /// `ExtendedJSON.parseDocument` reads as a regex. Shell syntax and the stored-form reader keep
    /// it a document, the `$regex` query operator.
    static func legacyRegex(_ document: BSONDocument) -> (pattern: String, options: String)? {
        guard document.count == 2, case .string(let pattern)? = document["$regex"], case .string(let options)? = document["$options"] else {
            return nil
        }
        return (pattern, options)
    }

    /// Whether Extended JSON reads this document as something other than a document.
    static func isWrapperShaped(_ document: BSONDocument) -> Bool {
        hasWrapperKey(document) || legacyRegex(document) != nil
    }
}
