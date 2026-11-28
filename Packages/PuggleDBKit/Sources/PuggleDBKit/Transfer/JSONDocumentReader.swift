import Foundation

/// One top-level value cut out of JSON or shell-syntax text: its bytes, and where it starts.
struct JSONTextValue {
    var bytes: [UInt8]
    /// The line and column of its first byte, from 1. Columns count Unicode scalars.
    var line: Int
    var column: Int
    /// Its place among the top-level values, from 1: in an array, its item number.
    var number: Int
    var isArrayItem: Bool
    /// It ended on a later line than it started on.
    var spansLines: Bool
}

/// Cuts JSON or shell-syntax text into its top-level values without reading the whole text: an array's items, or
/// documents one after another (one per line or pretty-printed, with or without commas between them). It follows
/// strings, escapes, comments and regex literals, so a brace inside them doesn't count, across chunk boundaries.
///
/// A value that's broken in a way that would swallow the values after it ends early, so the rest still reads: a
/// string can't run onto the next line (JSON and shell syntax both forbid it), and a document that never closes ends
/// where a line starts with `{` at its own `{`'s column, when that can only be a new document: right after its first
/// line (one document per line), or in a document whose lines are indented (pretty-printed output indents what's
/// inside a document). Text written with line breaks but no indentation has no such clue, so it's never cut there.
/// The parser then reports the broken value's mistake.
struct JSONValueSplitter {
    private enum Container {
        case unknown
        case sequence
        case array
        case afterArray
    }

    private var window: ByteWindow
    private var container = Container.unknown
    private var number = 0
    private var line = 1
    private var column = 1
    private var lastWasCR = false
    /// The text starts with `[`.
    private(set) var sawArray = false

    init(_ source: any ChunkSource) {
        window = ByteWindow(source)
    }

    var consumed: Int64 { window.consumed }
    var total: Int64? { window.total }

    mutating func next() throws -> JSONTextValue? {
        while let byte = try window.peek() {
            switch byte {
            case UInt8(ascii: " "), UInt8(ascii: "\t"), UInt8(ascii: "\n"), UInt8(ascii: "\r"), 0x0B, 0x0C, UInt8(ascii: ","):
                // Commas may separate documents, as they separate an array's items.
                try consume()
                continue
            case UInt8(ascii: "/"):
                let next = try window.peek(1)
                if next == UInt8(ascii: "/") {
                    try skipLineComment()
                    continue
                }
                if next == UInt8(ascii: "*") {
                    try skipBlockComment()
                    continue
                }
            default:
                break
            }
            switch container {
            case .unknown:
                if byte == UInt8(ascii: "[") {
                    container = .array
                    sawArray = true
                    try consume()
                    continue
                }
                container = .sequence
            case .afterArray:
                if byte == UInt8(ascii: "[") {
                    container = .array
                    try consume()
                    continue
                }
            case .array:
                if byte == UInt8(ascii: "]") {
                    container = .afterArray
                    try consume()
                    continue
                }
            case .sequence:
                break
            }
            number += 1
            return try cutValue()
        }
        return nil
    }

    private mutating func cutValue() throws -> JSONTextValue {
        let startLine = line
        let startColumn = column
        let isArrayItem = container == .array
        let isDocument = try window.peek() == UInt8(ascii: "{")
        window.mark = window.position
        defer { window.mark = nil }
        // A line inside the document starts further in than the document: it's indented.
        var isIndented = false
        var depth = 0
        // A value that isn't a document or an array has started (a number, a string, stray text).
        var isScalar = false
        scan: while let byte = try window.peek() {
            switch byte {
            case UInt8(ascii: "{"), UInt8(ascii: "["):
                // A scalar runs into the next value: `42 {…}`.
                if depth == 0, isScalar { break scan }
                depth += 1
                try consume()
            case UInt8(ascii: "}"), UInt8(ascii: "]"):
                if depth == 0 {
                    // An array's end after its last item, or a stray closer read as text.
                    if isArrayItem, byte == UInt8(ascii: "]") { break scan }
                    isScalar = true
                    try consume()
                    continue
                }
                depth -= 1
                try consume()
                if depth == 0 { break scan }
            case UInt8(ascii: "\""), UInt8(ascii: "'"):
                if depth == 0 { isScalar = true }
                guard try skipString(quote: byte) else { break scan }
            case UInt8(ascii: "/"):
                let next = try window.peek(1)
                if next == UInt8(ascii: "/") {
                    try skipLineComment()
                } else if next == UInt8(ascii: "*") {
                    try skipBlockComment()
                } else if depth > 0 {
                    guard try skipRegex() else { break scan }
                } else {
                    isScalar = true
                    try consume()
                }
            case UInt8(ascii: ","):
                if depth == 0 { break scan }
                try consume()
            case UInt8(ascii: "\n"), UInt8(ascii: "\r"):
                if depth == 0 { break scan }
                if isDocument {
                    let next = try nextLineStart()
                    if next.byte == UInt8(ascii: "{"), next.column == startColumn, line == startLine || isIndented { break scan }
                    if next.column > startColumn, next.byte.map({ $0 != UInt8(ascii: "\n") && $0 != UInt8(ascii: "\r") }) == true { isIndented = true }
                }
                try consume()
            case UInt8(ascii: " "), UInt8(ascii: "\t"):
                try consume()
            default:
                if depth == 0 { isScalar = true }
                try consume()
            }
        }
        return JSONTextValue(
            bytes: Array(window.marked), line: startLine, column: startColumn, number: number, isArrayItem: isArrayItem,
            spansLines: line != startLine
        )
    }

    // MARK: Skipping

    /// A string in double or single quotes. False when a line break comes before its closing quote: strings can't
    /// span lines (a backslash before the line break continues it, as shell syntax allows).
    private mutating func skipString(quote: UInt8) throws -> Bool {
        try consume()
        while let byte = try window.peek() {
            switch byte {
            case quote:
                try consume()
                return true
            case UInt8(ascii: "\\"):
                try consume()
                if let escaped = try window.peek() {
                    try consume()
                    if escaped == UInt8(ascii: "\r"), try window.peek() == UInt8(ascii: "\n") { try consume() }
                }
            case UInt8(ascii: "\n"), UInt8(ascii: "\r"):
                return false
            default:
                try consume()
            }
        }
        return true
    }

    /// A regex literal, `/pattern/`: a `/` inside a character class or after a backslash doesn't end it. False when a
    /// line break comes first.
    private mutating func skipRegex() throws -> Bool {
        try consume()
        var inClass = false
        while let byte = try window.peek() {
            switch byte {
            case UInt8(ascii: "\n"), UInt8(ascii: "\r"):
                return false
            case UInt8(ascii: "\\"):
                try consume()
                if let escaped = try window.peek(), escaped != UInt8(ascii: "\n"), escaped != UInt8(ascii: "\r") { try consume() }
            case UInt8(ascii: "["):
                inClass = true
                try consume()
            case UInt8(ascii: "]"):
                inClass = false
                try consume()
            case UInt8(ascii: "/") where !inClass:
                try consume()
                return true
            default:
                try consume()
            }
        }
        return true
    }

    private mutating func skipLineComment() throws {
        while let byte = try window.peek(), byte != UInt8(ascii: "\n"), byte != UInt8(ascii: "\r") {
            try consume()
        }
    }

    private mutating func skipBlockComment() throws {
        try consume()
        try consume()
        while let byte = try window.peek() {
            if byte == UInt8(ascii: "*"), try window.peek(1) == UInt8(ascii: "/") {
                try consume()
                try consume()
                return
            }
            try consume()
        }
    }

    /// The line after the line break at the next position: the column of its first byte after its indentation, and
    /// that byte (nil at the end of the text).
    private mutating func nextLineStart() throws -> (column: Int, byte: UInt8?) {
        var offset = 1
        if try window.peek() == UInt8(ascii: "\r"), try window.peek(1) == UInt8(ascii: "\n") { offset = 2 }
        var column = 1
        while let byte = try window.peek(offset), byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t") {
            offset += 1
            column += 1
        }
        return (column, try window.peek(offset))
    }

    /// Takes the next byte, counting lines (`\n`, `\r\n` or `\r`) and columns.
    private mutating func consume() throws {
        guard let byte = try window.peek() else { return }
        window.advance()
        switch byte {
        case UInt8(ascii: "\n"):
            if !lastWasCR { line += 1 }
            column = 1
            lastWasCR = false
        case UInt8(ascii: "\r"):
            line += 1
            column = 1
            lastWasCR = true
        default:
            if byte & 0xC0 != 0x80 { column += 1 }
            lastWasCR = false
        }
    }
}

/// Reads documents from JSON or shell-syntax text: an array of documents, or documents one after another. Each is
/// read as Extended JSON first (canonical, relaxed or the older forms), then, if that fails, as shell syntax
/// (`ObjectId("…")`, unquoted keys, single quotes). A value that doesn't read, or isn't a document, is an issue with
/// where it is: its line, or in an array its item number.
struct JSONDocumentReader {
    enum Item {
        case document(BSONDocument, location: DocumentLocation)
        case failure(TransferIssue)
    }

    private var splitter: JSONValueSplitter
    /// Some document needed shell syntax.
    private(set) var usedShellSyntax = false
    /// Some document took more than one line.
    private(set) var hasMultilineDocuments = false

    init(_ source: any ChunkSource) {
        splitter = JSONValueSplitter(source)
    }

    var sawArray: Bool { splitter.sawArray }
    var consumed: Int64 { splitter.consumed }
    var total: Int64? { splitter.total }

    mutating func next() throws -> Item? {
        guard let value = try splitter.next() else { return nil }
        let location: DocumentLocation = value.isArrayItem ? .arrayItem(value.number) : .line(value.line)
        let text = String(decoding: value.bytes, as: UTF8.self)
        guard text.utf8.elementsEqual(value.bytes) else {
            return .failure(TransferIssue(location: location.description, message: "The text isn’t valid UTF-8."))
        }
        guard value.bytes.first(where: { !Self.isSpace($0) }) == UInt8(ascii: "{") else {
            let shown = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return .failure(TransferIssue(location: location.description, message: "Found \(TransferText.quoted(shown)) where a document should be."))
        }
        if value.spansLines { hasMultilineDocuments = true }
        let jsonError: ShellSyntaxError
        do {
            return .document(try ExtendedJSON.parseDocument(text), location: location)
        } catch {
            jsonError = error
        }
        do {
            let document = try ShellSyntax.parseDocument(text)
            usedShellSyntax = true
            return .document(document, location: location)
        } catch {
            // The reading that got further explains the mistake better; shell syntax reads more, so it wins a tie.
            let chosen = error.utf16Offset >= jsonError.utf16Offset ? error : jsonError
            return .failure(issue(chosen, in: value, location: location))
        }
    }

    /// The parser's error placed in the whole text: its line, and on the value's first line its column too.
    private func issue(_ error: ShellSyntaxError, in value: JSONTextValue, location: DocumentLocation) -> TransferIssue {
        let line = value.line + error.line - 1
        let column = error.line == 1 ? value.column + error.column - 1 : error.column
        if value.isArrayItem {
            return TransferIssue(location: location.description, message: "Line \(TransferText.number(line)), column \(column): \(error.message).")
        }
        return TransferIssue(location: DocumentLocation.line(line).description, message: "Column \(column): \(error.message).")
    }

    /// What was found, in a few words, once some of the text has been read.
    var summary: String {
        if sawArray { return usedShellSyntax ? "JSON array of shell syntax" : "JSON array of Extended JSON" }
        if hasMultilineDocuments { return usedShellSyntax ? "Shell syntax" : "Extended JSON documents" }
        return usedShellSyntax ? "Shell syntax, one document per line" : "JSON Lines"
    }

    private static func isSpace(_ byte: UInt8) -> Bool {
        byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t") || byte == UInt8(ascii: "\n") || byte == UInt8(ascii: "\r") || byte == 0x0B || byte == 0x0C
    }
}
