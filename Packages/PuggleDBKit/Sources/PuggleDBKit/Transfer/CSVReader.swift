import Foundation

/// One record of a CSV source: its cells as text, and where it is.
struct CSVRecord {
    var cells: [String]
    /// Its row, counted from 1 as a spreadsheet counts them: skipped lines and the header count, and a record whose
    /// quoted cell holds line breaks is still one row.
    var row: Int
    /// A quoted cell never closed, so the record ran to the end of the text.
    var hasUnclosedQuote = false
    /// A cell isn't valid UTF-8 text.
    var hasInvalidText = false
    /// An empty line: one empty cell, not quoted.
    var isBlank = false
    /// Whether each cell started with the qualifier: a quoted empty cell is an empty string, where an unquoted one
    /// may be read as NULL.
    var quoted: [Bool] = []
}

/// Reads CSV records as RFC 4180 describes them, a few at a time: cells between delimiters, a cell that starts with
/// the qualifier quoted up to the next lone qualifier (a doubled one is the character itself), delimiters and line
/// breaks inside quotes kept, and lines ending in CRLF, LF or CR. Text after a closing qualifier is kept, as
/// spreadsheets keep it. Delimiters and qualifiers may be longer than one character.
struct CSVRecordReader {
    private var window: ByteWindow
    private let delimiter: [UInt8]
    private let qualifier: [UInt8]
    private var row = 0

    /// - Parameter qualifier: empty for cells that are never quoted.
    init(_ source: any ChunkSource, delimiter: String, qualifier: String) {
        window = ByteWindow(source)
        self.delimiter = Array(delimiter.utf8)
        self.qualifier = Array(qualifier.utf8)
    }

    var consumed: Int64 { window.consumed }
    var total: Int64? { window.total }

    /// Skips lines as they are, before the records start: a title or a note above the header.
    mutating func skipLines(_ count: Int) throws {
        for _ in 0..<max(count, 0) {
            guard try window.peek() != nil else { return }
            row += 1
            while let byte = try window.peek() {
                window.advance()
                if byte == UInt8(ascii: "\n") { break }
                if byte == UInt8(ascii: "\r") {
                    if try window.peek() == UInt8(ascii: "\n") { window.advance() }
                    break
                }
            }
        }
    }

    /// Up to `count` bytes as they are, and whether they reach the end of the text: a sample of what follows.
    mutating func takeBytes(_ count: Int) throws -> (bytes: [UInt8], reachesEnd: Bool) {
        var bytes: [UInt8] = []
        while bytes.count < count, let byte = try window.peek() {
            bytes.append(byte)
            window.advance()
        }
        return (bytes, try window.peek() == nil)
    }

    mutating func next() throws -> CSVRecord? {
        guard try window.peek() != nil else { return nil }
        row += 1
        var record = CSVRecord(cells: [], row: row)
        var cell: [UInt8] = []
        var anyQuoted = false
        var cellQuoted = false

        func finishCell() {
            let text = String(decoding: cell, as: UTF8.self)
            if !text.utf8.elementsEqual(cell) { record.hasInvalidText = true }
            record.cells.append(text)
            record.quoted.append(cellQuoted)
            cellQuoted = false
            cell.removeAll(keepingCapacity: true)
        }

        cells: while true {
            if let first = qualifier.first, try window.peek() == first, try window.matches(qualifier) {
                anyQuoted = true
                cellQuoted = true
                window.advance(qualifier.count)
                quoted: while true {
                    guard let byte = try window.peek() else {
                        record.hasUnclosedQuote = true
                        finishCell()
                        break cells
                    }
                    if byte == first, try window.matches(qualifier) {
                        window.advance(qualifier.count)
                        guard try window.matches(qualifier) else { break quoted }
                        cell += qualifier
                        window.advance(qualifier.count)
                        continue
                    }
                    cell.append(byte)
                    window.advance()
                }
            }
            while true {
                guard let byte = try window.peek() else {
                    finishCell()
                    break cells
                }
                if byte == delimiter.first, try window.matches(delimiter) {
                    window.advance(delimiter.count)
                    finishCell()
                    continue cells
                }
                if byte == UInt8(ascii: "\n") {
                    window.advance()
                    finishCell()
                    break cells
                }
                if byte == UInt8(ascii: "\r") {
                    window.advance()
                    if try window.peek() == UInt8(ascii: "\n") { window.advance() }
                    finishCell()
                    break cells
                }
                cell.append(byte)
                window.advance()
            }
        }
        record.isBlank = record.cells.count == 1 && record.cells[0].isEmpty && !anyQuoted
        return record
    }
}

/// Finds a CSV source's delimiter from its first lines: of ",", ";", tab and "|", the one that splits the most lines
/// into the same number of cells (outside quotes), more than one; ties go to more cells, then to that order.
enum CSVDelimiterDetection {
    static let candidates = [",", ";", "\t", "|"]
    /// How much of the source is looked at.
    static let sampleBytes = 64 * 1024
    static let sampleRecords = 50

    static func detect(in input: ImportInput, skippedLines: Int, qualifier: String, chunkSize: Int) throws -> String {
        if case .file(let url) = input, url.pathExtension.lowercased() == "tsv" { return "\t" }
        // The sample starts after the skipped lines.
        var reader = CSVRecordReader(try ImportSources.text(input, chunkSize: chunkSize), delimiter: ",", qualifier: qualifier)
        try reader.skipLines(skippedLines)
        let (sample, isComplete) = try reader.takeBytes(sampleBytes)
        return detect(sample: sample, qualifier: qualifier, isComplete: isComplete)
    }

    static func detect(sample: [UInt8], qualifier: String, isComplete: Bool) -> String {
        var best: (delimiter: String, consistency: Double, cells: Int)?
        for candidate in candidates {
            var reader = CSVRecordReader(MemoryChunkSource(sample), delimiter: candidate, qualifier: qualifier)
            var counts: [Int] = []
            while counts.count < sampleRecords, let record = try? reader.next() {
                if record.isBlank || record.hasUnclosedQuote { continue }
                counts.append(record.cells.count)
            }
            // A cut-off sample may end partway through its last record.
            if !isComplete, counts.count > 1 { counts.removeLast() }
            let tally = Dictionary(counts.map { ($0, 1) }, uniquingKeysWith: +)
            guard let (cells, lines) = tally.max(by: { ($0.value, $0.key) < ($1.value, $1.key) }), cells > 1 else { continue }
            let consistency = Double(lines) / Double(counts.count)
            if let current = best, (consistency, cells) <= (current.consistency, current.cells) { continue }
            best = (candidate, consistency, cells)
        }
        return best?.delimiter ?? ","
    }
}
