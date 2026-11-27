/// Formatted shell-syntax text plus the ranges of its leaf values, so the JSON view can color
/// each value by type without parsing the text again.
public struct ShellSyntaxRendering: Sendable, Equatable {
    /// One leaf value (not a key, brace or comma) and its BSON type.
    public struct Span: Sendable, Equatable {
        /// UTF-16 offsets, ready for `NSRange` and `NSTextStorage`.
        public var utf16Range: Range<Int>
        public var type: BSONType
    }

    public var text: String
    public var spans: [Span]
    /// Each document's UTF-16 range in `text`, in order, so the JSON view knows which document a
    /// caret is in (Copy Document). Recorded by `ShellSyntax.render(_:)`; empty otherwise.
    public var documentRanges: [Range<Int>] = []
}
