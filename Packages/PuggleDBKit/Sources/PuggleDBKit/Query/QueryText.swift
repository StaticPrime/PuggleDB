import Foundation

/// The query bar's five fields as typed. Parsing happens locally, so invalid input never
/// reaches the server.
public struct QueryText: Hashable, Sendable, Codable {
    public var filter: String
    public var projection: String
    public var sort: String
    public var skip: String
    public var limit: String

    public init(filter: String = "", projection: String = "", sort: String = "", skip: String = "", limit: String = "") {
        self.filter = filter
        self.projection = projection
        self.sort = sort
        self.skip = skip
        self.limit = limit
    }

    /// The query these fields describe, or every field's error in field order. Empty fields
    /// mean no filter, every field, natural order, no skip and no limit. Options the bar
    /// doesn't show (hint, collation, …) come from `base`.
    public func querySpec(base: QuerySpec = QuerySpec()) -> Result<QuerySpec, QueryTextError> {
        var spec = base
        var errors: [QueryFieldError] = []
        func document(_ text: String, _ field: QueryField) -> BSONDocument? {
            guard !Self.isBlank(text) else { return nil }
            do {
                return try ShellSyntax.parseDocument(text)
            } catch {
                errors.append(QueryFieldError(field: field, text: text, syntaxError: error))
                return nil
            }
        }
        func count(_ text: String, _ field: QueryField) -> Int? {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            guard let number = Int(decimalDigits: trimmed[...]) else {
                errors.append(QueryFieldError(field: field, text: text, message: "\(field.displayName) must be a whole number, 0 or more."))
                return nil
            }
            return number
        }
        spec.filter = document(filter, .filter) ?? [:]
        spec.projection = document(projection, .projection)
        spec.sort = document(sort, .sort)
        spec.skip = count(skip, .skip) ?? 0
        // A limit of 0 means no limit, as it does to MongoDB itself.
        spec.limit = count(limit, .limit).flatMap { $0 == 0 ? nil : $0 }
        return errors.isEmpty ? .success(spec) : .failure(QueryTextError(fields: errors))
    }

    private static func isBlank(_ text: String) -> Bool {
        text.allSatisfy(\.isWhitespace)
    }
}

/// The query bar's fields, in order.
public enum QueryField: String, Hashable, Sendable, CaseIterable {
    case filter, projection, sort, skip, limit

    public var displayName: String { rawValue.capitalized }
}

/// Every invalid field. The UI outlines each one and shows the first under the query bar.
public struct QueryTextError: Error, Hashable, Sendable {
    public var fields: [QueryFieldError]

    public func error(for field: QueryField) -> QueryFieldError? {
        fields.first { $0.field == field }
    }
}

/// One field's problem, ready to show: for Filter, Projection and Sort, the echoed line with
/// a caret under the problem, then the message and column.
public struct QueryFieldError: Hashable, Sendable {
    public var field: QueryField
    /// "Invalid filter at column 11: string values need quotes, like "shipped".": always a whole
    /// sentence, so the query bar can add " Nothing was sent to the server.".
    public var summary: String
    /// The problem's line and where the caret goes, for shell-syntax fields.
    public var echo: ErrorEcho?
    /// UTF-16 offset of the problem in the field's text, to put the insertion point there.
    public var utf16Offset: Int?

    init(field: QueryField, text: String, syntaxError: ShellSyntaxError) {
        self.field = field
        let place = syntaxError.line > 1 ? "line \(syntaxError.line), column \(syntaxError.column)" : "column \(syntaxError.column)"
        // `message` is a fragment with no final punctuation (ShellSyntaxError), so the period is
        // always added; one ending in "." is the text quoted, like the escape `\.`.
        summary = "Invalid \(field.rawValue) at \(place): \(syntaxError.message)."
        echo = ErrorEcho(text: text, line: syntaxError.line, column: syntaxError.column)
        utf16Offset = syntaxError.utf16Offset
    }

    init(field: QueryField, text: String, message: String) {
        self.field = field
        summary = message
        echo = nil
        utf16Offset = nil
    }
}

/// A line of the user's text with a caret under one character, drawn in a monospaced font.
public struct ErrorEcho: Hashable, Sendable {
    public var line: String
    /// Characters before the caret.
    public var caretOffset: Int

    /// `line` and `column` are 1-based, as `ShellSyntaxError` reports them. A column past the end
    /// (an unexpected end of text) puts the caret just after the last character.
    public init(text: String, line: Int, column: Int) {
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        let index = min(max(line - 1, 0), max(lines.count - 1, 0))
        self.line = lines.isEmpty ? "" : String(lines[index])
        caretOffset = min(max(column - 1, 0), self.line.count)
    }

    /// The caret line: spaces, then `^`.
    public var caretLine: String {
        String(repeating: " ", count: caretOffset) + "^"
    }
}
