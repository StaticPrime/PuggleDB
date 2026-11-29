import Foundation

// MARK: Results

/// What a format made of a value’s bytes: what to show, the text to copy, and the text to edit.
public struct RedisFormattedValue: Hashable, Sendable {
    /// The format that read the bytes.
    public var format: RedisValueFormat
    /// What to show.
    public var content: RedisFormattedContent
    /// The compression the value was stored with, when it was decompressed before it was formatted.
    public var decompressedFrom: RedisCompression?
    /// Where the edit text comes from; it’s only worked out when it’s asked for, since most values are only looked at.
    var editSource: EditSource

    /// Where a value’s edit text comes from.
    enum EditSource: Hashable, Sendable {
        /// The format can’t write values back.
        case none
        case text(String)
        /// The tree, pretty-printed with four spaces.
        case tree
        /// JSON source, laid out again with four spaces and every token as written.
        case layout(String)
    }

    /// A formatted value with its edit text worked out already (nil when it can’t be edited).
    public init(format: RedisValueFormat, content: RedisFormattedContent, editText: String?, decompressedFrom: RedisCompression? = nil) {
        self.format = format
        self.content = content
        self.decompressedFrom = decompressedFrom
        editSource = editText.map { .text($0) } ?? .none
    }

    /// A formatted value whose edit text is worked out when it’s asked for.
    init(format: RedisValueFormat, content: RedisFormattedContent, editSource: EditSource) {
        self.format = format
        self.content = content
        self.editSource = editSource
    }

    /// The text the editor starts with: the format’s serialized form (trees pretty-printed with four spaces, JSON
    /// with its keys in order and duplicates kept), or the raw text when the bytes weren’t in the format. Nil when the
    /// format can’t write values back, or the value was decompressed (PuggleDB never compresses, so a decompressed
    /// value can’t be saved). Worked out each time it’s read.
    public var editText: String? {
        get {
            guard decompressedFrom == nil else { return nil }
            switch editSource {
            case .none: return nil
            case .text(let text): return text
            case .tree:
                if case .tree(let node) = content { return node.text(indent: 4) }
                return nil
            case .layout(let source): return (try? RedisJSONNode.layout(source, indent: 4)) ?? source
            }
        }
        set {
            editSource = newValue.map { .text($0) } ?? .none
        }
    }

    /// Whether the value can be edited in this format.
    public var isEditable: Bool { decompressedFrom == nil && editSource != .none }

    /// Why the bytes couldn’t be read in the format, when they couldn’t.
    public var failure: RedisFormatFailure? {
        if case .failed(let failure) = content { failure } else { nil }
    }

    /// The text Copy puts on the pasteboard: the text shown, a tree as pretty JSON (four spaces), and the value’s own
    /// text for a timestamp (the app may copy the date as it shows it instead) or for bytes the format couldn’t read.
    public var copyText: String {
        switch content {
        case .text(let text), .markdown(let text): text
        case .tree(let node): node.text(indent: 4)
        case .date(let timestamp): timestamp.text
        case .failed(let failure): failure.rawText
        }
    }

    /// The value on one line for a table cell: line breaks as “⏎”, trees as one-line JSON, dates in ISO 8601 (UTC),
    /// cut at `limit` characters with “…” (a `limit` of 0 or less shows everything).
    public func summary(limit: Int = 200) -> String {
        let text: String
        switch content {
        case .text(let value), .markdown(let value): text = value
        case .tree(let node): text = node.oneLineText
        case .date(let timestamp): text = timestamp.iso8601
        case .failed(let failure): text = failure.rawText
        }
        return RedisFormattedValue.cut(text, limit: limit)
    }

    /// The first `limit` characters with “…” when there were more, line breaks as “⏎”.
    static func cut(_ text: String, limit: Int) -> String {
        var shown = Substring(text)
        var wasCut = false
        if limit > 0, let end = text.index(text.startIndex, offsetBy: limit, limitedBy: text.endIndex), end < text.endIndex {
            shown = text[..<end]
            wasCut = true
        }
        var result = shown.contains(where: \.isNewline) ? String(shown.map { $0.isNewline ? "⏎" : $0 }) : String(shown)
        if wasCut { result += "…" }
        return result
    }
}

/// What a formatted value shows.
public enum RedisFormattedContent: Hashable, Sendable {
    /// Text shown as it is: Unicode, ASCII, Binary and Hex, a vector format’s value that holds text, and field names in
    /// a vector format.
    case text(String)
    /// Markdown source, for the app to render (without remote images or HTML).
    case markdown(String)
    /// A tree of values: JSON, and what MessagePack, Pickle, Protobuf, PHP, Java and the vector formats decode to.
    case tree(RedisJSONNode)
    /// A moment read from a timestamp, for the app to show in its date format and time zone.
    case date(RedisTimestamp)
    /// The bytes aren’t in the format: why, and the value as text instead.
    case failed(RedisFormatFailure)
}

/// Why a value couldn’t be read in a format, and the value as text instead.
public struct RedisFormatFailure: Hashable, Sendable {
    /// The format the value didn’t read in.
    public var format: RedisValueFormat
    /// What was wrong, as a clause: “byte 0xc1 at offset 3 is never used in MessagePack”.
    public var reason: String
    /// The bytes as UTF-8 text, with bytes that aren’t UTF-8 shown as U+FFFD.
    public var rawText: String

    /// A failure for a format, a reason clause and the value’s text.
    public init(format: RedisValueFormat, reason: String, rawText: String) {
        self.format = format
        self.reason = reason
        self.rawText = rawText
    }

    /// A sentence for a tooltip: “Couldn’t read the value as MessagePack: byte 0xc1 at offset 3 is never used.”
    public var message: String { "Couldn’t read the value as \(format.displayName): \(reason)." }
}

// MARK: Errors

/// Why edited text couldn’t be turned into a value’s bytes in a format.
public struct RedisFormatError: Error, Hashable, Sendable, LocalizedError {
    /// What kind of problem it is.
    public enum Kind: String, Hashable, Sendable {
        /// The text isn’t written in the format (JSON that doesn’t parse, a stray backslash in ASCII). The app can offer
        /// to save it as plain Unicode text instead.
        case syntax
        /// The text reads, but the format can’t hold one of its values (a number too big for MessagePack).
        case unrepresentable
    }

    /// Where in the text a problem is: 1-based line and column (in characters).
    public struct Position: Hashable, Sendable {
        /// The line, counting from 1.
        public var line: Int
        /// The column in characters, counting from 1.
        public var column: Int

        /// A position at a line and column.
        public init(line: Int, column: Int) {
            self.line = line
            self.column = column
        }

        /// The position of a UTF-8 offset in text.
        init(_ utf8: [UInt8], offset: Int) {
            let end = min(max(offset, 0), utf8.count)
            var line = 1
            var lineStart = 0
            for index in 0..<end where utf8[index] == 0x0A {
                line += 1
                lineStart = index + 1
            }
            self.line = line
            column = String(decoding: utf8[lineStart..<end], as: UTF8.self).count + 1
        }
    }

    /// The format the text was being saved in.
    public var format: RedisValueFormat
    /// Whether the text isn’t written in the format, or holds what the format can’t.
    public var kind: Kind
    /// What’s wrong, as a clause: “a comma or a closing bracket must come next”.
    public var reason: String
    /// Where in the text the problem is, when it’s at one place.
    public var position: Position?

    /// An error for a format, its kind, a reason clause and where it is.
    public init(format: RedisValueFormat, kind: Kind = .syntax, reason: String, position: Position? = nil) {
        self.format = format
        self.kind = kind
        self.reason = reason
        self.position = position
    }

    /// A sentence: “Couldn’t save the text as JSON: a comma or a closing bracket must come next (line 3, column 5).”
    public var errorDescription: String? {
        let place = position.map { " (line \($0.line), column \($0.column))" } ?? ""
        return "Couldn’t save the text as \(format.displayName): \(reason)\(place)."
    }
}
