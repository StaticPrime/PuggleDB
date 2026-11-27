/// The text people read and type: shell-style literals in which every non-JSON type
/// has a constructor (`NumberLong(42)`, `ObjectId("…")`, `ISODate("…")`, `NumberDecimal("…")`)
/// and doubles always carry a decimal point, so a bare `42` is always an Int32.
///
/// The parser also accepts relaxed and canonical Extended JSON. Formatting then parsing returns
/// every BSON value unchanged (the BSON corpus tests prove it), except in a document whose text
/// is ambiguous (`hasAmbiguousText(_:)`): a literal subdocument shaped like an Extended JSON type
/// wrapper, such as `{ $oid: "…" }` stored as plain fields, reads back as that type or not at
/// all, and a repeated field name is refused. `DocumentPage` marks those documents.
public enum ShellSyntax {
    /// One value on one line, as the tree and table views show it.
    public static func format(_ value: BSONValue) -> String {
        var formatter = ShellSyntaxFormatter(style: .inline)
        formatter.write(value)
        return formatter.rendering.text
    }

    /// One document, pretty-printed with two-space indentation, as the JSON view shows it.
    public static func formatPretty(_ document: BSONDocument) -> String {
        render([document]).text
    }

    /// Pretty-printed documents separated by blank lines, with a colored span per leaf value and
    /// each document's range.
    public static func render(_ documents: [BSONDocument]) -> ShellSyntaxRendering {
        var formatter = ShellSyntaxFormatter(style: .pretty)
        var documentRanges: [Range<Int>] = []
        documentRanges.reserveCapacity(documents.count)
        for (index, document) in documents.enumerated() {
            if index > 0 { formatter.writeRaw("\n\n") }
            let start = formatter.utf16Count
            formatter.write(.document(document))
            documentRanges.append(start..<formatter.utf16Count)
        }
        var rendering = formatter.rendering
        rendering.documentRanges = documentRanges
        return rendering
    }

    /// Parses one document, such as a filter, projection or sort.
    public static func parseDocument(_ text: String) throws(ShellSyntaxError) -> BSONDocument {
        var parser = ShellSyntaxParser(text, mode: .shell)
        return try parser.parseTopLevelDocument()
    }

    /// Parses one value of any type.
    public static func parseValue(_ text: String) throws(ShellSyntaxError) -> BSONValue {
        var parser = ShellSyntaxParser(text, mode: .shell)
        return try parser.parseTopLevelValue()
    }

    /// Whether this document's text, in shell syntax or Extended JSON, may not read back as the
    /// same document, so it must never be written back from that text. MongoDB 5.0+ stores
    /// `$`-prefixed field names, so a document can hold a literal `{ $oid: "…" }`,
    /// `{ $numberDecimal: "…" }` or `$regex`/`$options` pair of strings, which reads back as that
    /// type or is refused. BSON also allows a repeated field name, which typed text refuses.
    public static func hasAmbiguousText(_ document: BSONDocument) -> Bool {
        if ExtendedJSONWrapper.isWrapperShaped(document) || hasRepeatedName(document) { return true }
        return document.contains { holdsAmbiguousText($0.value) }
    }

    private static func holdsAmbiguousText(_ value: BSONValue) -> Bool {
        switch value {
        case .document(let document): hasAmbiguousText(document)
        case .array(let elements): elements.contains(where: holdsAmbiguousText)
        case .javascriptWithScope(_, let scope): hasAmbiguousText(scope)
        default: false
        }
    }

    /// By UTF-8 bytes, as BSON and the parser compare names.
    private static func hasRepeatedName(_ document: BSONDocument) -> Bool {
        var names: Set<[UInt8]> = []
        return document.contains { !names.insert(Array($0.key.utf8)).inserted }
    }
}
