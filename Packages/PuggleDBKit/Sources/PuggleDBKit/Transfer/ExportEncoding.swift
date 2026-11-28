import Foundation

/// Writes documents as an export's text, a document at a time, as UTF-8 bytes appended to a buffer: JSON in its
/// flavor and layout, or CSV rows under their header.
struct ExportTextEncoder {
    private enum Kind {
        case json(JSONExportOptions)
        case csv(CSVRowWriter)
    }

    private let kind: Kind
    private var written = 0
    private var json: ExtendedJSONWriter?

    /// - Parameter fields: a CSV export's columns (ignored for JSON).
    init(format: ExportFormat, fields: [String]) {
        switch format {
        case .json(let options):
            kind = .json(options)
            if options.flavor != .shell {
                json = ExtendedJSONWriter(relaxed: options.flavor == .relaxed, pretty: options.pretty, depth: options.layout == .array && options.pretty ? 1 : 0)
            }
        case .csv(let options):
            kind = .csv(CSVRowWriter(options: options, fields: fields))
        case .bsonDump:
            // Never used: a dump isn't text. Shell syntax stands in, as in the preview.
            kind = .json(JSONExportOptions(flavor: .shell, layout: .documents, pretty: true))
        }
    }

    /// What comes before the first document: an array's `[`, a CSV header.
    func start(into buffer: inout [UInt8]) {
        switch kind {
        case .json(let options):
            if options.layout == .array { buffer.append(UInt8(ascii: "[")) }
        case .csv(let writer):
            writer.writeHeader(into: &buffer)
        }
    }

    mutating func encode(_ document: BSONDocument, into buffer: inout [UInt8]) {
        defer { written += 1 }
        switch kind {
        case .json(let options):
            if options.layout == .array {
                if written > 0 { buffer.append(UInt8(ascii: ",")) }
                if options.pretty { buffer.append(contentsOf: "\n  ".utf8) }
            }
            if options.flavor == .shell {
                if options.pretty {
                    let text = ShellSyntax.formatPretty(document)
                    // Strings never hold a raw line break, so every one is the layout's.
                    buffer.append(contentsOf: (options.layout == .array ? text.replacingOccurrences(of: "\n", with: "\n  ") : text).utf8)
                } else {
                    buffer.append(contentsOf: ShellSyntax.format(.document(document)).utf8)
                }
            } else if json != nil {
                // In place, so the writer's storage is reused from document to document.
                json?.reset()
                json?.write(.document(document))
                buffer.append(contentsOf: json?.bytes ?? [])
            }
            if options.layout == .documents { buffer.append(UInt8(ascii: "\n")) }
        case .csv(let writer):
            writer.writeRow(document, into: &buffer)
        }
    }

    /// What comes after the last document: an array's `]`.
    func finish(into buffer: inout [UInt8]) {
        guard case .json(let options) = kind, options.layout == .array else { return }
        if options.pretty, written > 0 { buffer.append(UInt8(ascii: "\n")) }
        buffer.append(contentsOf: "]\n".utf8)
    }
}

/// CSV rows: each field path's value as a cell, quoted when it must be.
struct CSVRowWriter {
    private struct Field {
        var name: String
        var path: FieldPath
    }

    private let options: CSVExportOptions
    private let fields: [Field]
    private let delimiter: [UInt8]
    private let lineEnding: [UInt8]

    init(options: CSVExportOptions, fields: [String]) {
        self.options = options
        self.fields = fields.map { Field(name: $0, path: FieldPath(dotted: $0)) }
        delimiter = Array(options.delimiter.utf8)
        lineEnding = options.lineEnding == .crlf ? [UInt8(ascii: "\r"), UInt8(ascii: "\n")] : [UInt8(ascii: "\n")]
    }

    func writeHeader(into buffer: inout [UInt8]) {
        guard options.includesHeader, !fields.isEmpty else { return }
        writeLine(fields.map(\.name), into: &buffer)
    }

    func writeRow(_ document: BSONDocument, into buffer: inout [UInt8]) {
        writeLine(fields.map { Self.cell(value(of: $0, in: document), nullStyle: options.nullStyle) }, into: &buffer)
    }

    /// The value at a field's path: through embedded documents and array items, or a field whose own name has dots.
    private func value(of field: Field, in document: BSONDocument) -> BSONValue? {
        if let value = document.value(at: field.path) { return value }
        return field.path.keys.count > 1 ? document[field.name] : nil
    }

    private func writeLine(_ cells: [String], into buffer: inout [UInt8]) {
        for (index, cell) in cells.enumerated() {
            if index > 0 { buffer.append(contentsOf: delimiter) }
            appendCell(cell, into: &buffer)
        }
        buffer.append(contentsOf: lineEnding)
    }

    /// A cell, in quotes (with its quotes doubled) when it holds the delimiter, a quote or a line break, or starts or
    /// ends with a space, which readers would otherwise trim or misread.
    private func appendCell(_ cell: String, into buffer: inout [UInt8]) {
        let utf8 = cell.utf8
        let needsQuotes = utf8.first == UInt8(ascii: " ") || utf8.last == UInt8(ascii: " ")
            || utf8.contains(where: { $0 == UInt8(ascii: "\"") || $0 == UInt8(ascii: "\n") || $0 == UInt8(ascii: "\r") })
            || (!delimiter.isEmpty && Self.contains(Array(utf8), delimiter))
        guard needsQuotes else {
            buffer.append(contentsOf: utf8)
            return
        }
        buffer.append(UInt8(ascii: "\""))
        for byte in utf8 {
            if byte == UInt8(ascii: "\"") { buffer.append(byte) }
            buffer.append(byte)
        }
        buffer.append(UInt8(ascii: "\""))
    }

    private static func contains(_ bytes: [UInt8], _ part: [UInt8]) -> Bool {
        guard let first = part.first, bytes.count >= part.count else { return false }
        if part.count == 1 { return bytes.contains(first) }
        for start in 0...(bytes.count - part.count) where bytes[start] == first && bytes[start..<start + part.count].elementsEqual(part) {
            return true
        }
        return false
    }

    /// A value as a cell: text as it is, numbers as digits, true/false, a date in ISO 8601 (UTC, with milliseconds),
    /// an ObjectId's hex, a UUID's string, other binary as base64, an embedded document or array as compact relaxed
    /// Extended JSON, and anything else in shell syntax. Null and a missing field follow `nullStyle`.
    static func cell(_ value: BSONValue?, nullStyle: CSVExportOptions.NullStyle) -> String {
        switch value {
        case nil, .null?:
            return nullStyle == .empty ? "" : "null"
        case .string(let string)?:
            return string
        case .int32(let int)?:
            return String(int)
        case .int64(let int)?:
            return String(int)
        case .double(let double)?:
            return ExtendedJSON.doubleString(double)
        case .decimal128(let decimal)?:
            return decimal.description
        case .bool(let bool)?:
            return bool ? "true" : "false"
        case .date(let date)?:
            return date.iso8601String ?? ShellSyntax.format(.date(date))
        case .objectId(let id)?:
            return id.hex
        case .binary(let binary)?:
            return binary.uuid.map { $0.uuidString.lowercased() } ?? binary.data.base64EncodedString()
        case .document?, .array?:
            return ExtendedJSON.string(value ?? .null, relaxed: true, pretty: false)
        case let other?:
            return ShellSyntax.format(other)
        }
    }
}
