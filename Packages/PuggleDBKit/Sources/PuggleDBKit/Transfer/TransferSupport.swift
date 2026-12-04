import Foundation

/// Sends a job's progress at most five times a second, and always when the job finishes, so a fast job doesn't
/// flood the app with updates.
struct ProgressReporter {
    static let interval = Duration.milliseconds(200)

    var progress: TransferProgress
    private let send: @Sendable (TransferProgress) -> Void
    private let clock = ContinuousClock()
    private var lastSent: ContinuousClock.Instant?

    init(_ progress: TransferProgress = TransferProgress(), send: @escaping @Sendable (TransferProgress) -> Void) {
        self.progress = progress
        self.send = send
    }

    /// Sends the progress unless the last report was less than `interval` ago.
    mutating func report() {
        let now = clock.now
        if let lastSent, lastSent.duration(to: now) < Self.interval { return }
        lastSent = now
        send(progress)
    }

    /// Sends the progress whatever the time: at the start, when the item changes, and at the end.
    mutating func reportNow() {
        lastSent = clock.now
        send(progress)
    }
}

/// Numbers and quotes in the sentences jobs report.
enum TransferText {
    /// English grouping whatever the Mac's region, as the app's sentences are English.
    private static let numberStyle = IntegerFormatStyle<Int>(locale: Locale(identifier: "en_US"))

    /// "4,031", as issues and messages write counts and positions.
    static func number(_ value: Int) -> String {
        value.formatted(numberStyle)
    }

    /// "17.2 MB".
    static func megabytes(_ bytes: Int) -> String {
        let megabytes = Double(bytes) / Double(1024 * 1024)
        return megabytes.formatted(.number.precision(.fractionLength(0...1)).locale(Locale(identifier: "en_US"))) + " MB"
    }

    /// "a", "a and b", "a, b and c".
    static func list(_ items: [String]) -> String {
        guard items.count > 1, let last = items.last else { return items.first ?? "" }
        return items.dropLast().joined(separator: ", ") + " and " + last
    }

    /// The text in curly quotes, cut to `limit` characters with "…": “abc”.
    static func quoted(_ text: some StringProtocol, limit: Int = 40) -> String {
        let shown = text.count > limit ? String(text.prefix(limit)) + "…" : String(text)
        return "“" + shown + "”"
    }

    /// What an SQL import stops with when its rows waited longer than the server allows for another session’s lock
    /// (sent again in parts, they would only wait as long again): the server’s words, and where to find the session.
    static func lockWait(_ serverWords: String) -> String {
        "The import stopped, as another session held a lock it needed for longer than the server waits: " + serverWords + (serverWords.hasSuffix(".") ? "" : ".")
            + " Connection ▸ Locks shows which session it is: most often a transaction left open in a console. End its transaction, or stop it there, then import again."
    }
}

/// Where a document came from, as a person would look for it, made into words only when an issue needs them.
enum DocumentLocation: Hashable, Sendable {
    /// A line of a JSON file or text.
    case line(Int)
    /// An item of a JSON array.
    case arrayItem(Int)
    /// A row of a CSV file, counted as a spreadsheet counts them.
    case row(Int)
    /// A document of a BSON file, counted from 1, and the file's name when there are several.
    case document(Int, file: String?)
    /// A document read from a collection, by its `_id`, and the collection's name when there are several.
    case id(BSONValue?, collection: String?)

    var description: String {
        switch self {
        case .line(let line): "line " + TransferText.number(line)
        case .arrayItem(let number): "document " + TransferText.number(number)
        case .row(let row): "row " + TransferText.number(row)
        case .document(let number, let file?): file + ", document " + TransferText.number(number)
        case .document(let number, nil): "document " + TransferText.number(number)
        case .id(let id, let collection):
            [collection, id.map { "_id " + ShellSyntax.format($0) } ?? "a document without an _id"].compactMap { $0 }.joined(separator: ", ")
        }
    }
}

/// File names for collections: the dump layout's, which escapes as MongoDB's own tools do, and the plainer names of
/// JSON and CSV files.
enum TransferFileNames {
    /// A collection's name in a dump file's name: letters, digits and `-_.~` as they are, a space as `+`, anything
    /// else as `%XX` of its UTF-8 bytes, so `a/b` is `a%2Fb.bson`.
    static func dumpName(_ collection: String) -> String {
        var result = ""
        for byte in collection.utf8 {
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "0")...UInt8(ascii: "9"),
                 UInt8(ascii: "-"), UInt8(ascii: "_"), UInt8(ascii: "."), UInt8(ascii: "~"):
                result.unicodeScalars.append(Unicode.Scalar(byte))
            case UInt8(ascii: " "):
                result += "+"
            default:
                result += "%" + String(byte, radix: 16, uppercase: true).leftPadded(to: 2)
            }
        }
        return result
    }

    /// A dump file's name back to its collection's: `+` as a space, `%XX` as its byte. A name that doesn't unescape
    /// (an older dump that didn't escape, holding a `%` of its own) is taken as it is.
    static func collectionName(fromDumpName name: String) -> String {
        var bytes: [UInt8] = []
        var utf8 = Array(name.utf8)[...]
        while let byte = utf8.popFirst() {
            switch byte {
            case UInt8(ascii: "+"):
                bytes.append(UInt8(ascii: " "))
            case UInt8(ascii: "%"):
                guard utf8.count >= 2, let value = UInt8(String(decoding: utf8.prefix(2), as: UTF8.self), radix: 16) else { return name }
                bytes.append(value)
                utf8 = utf8.dropFirst(2)
            default:
                bytes.append(byte)
            }
        }
        let decoded = String(decoding: bytes, as: UTF8.self)
        return decoded.utf8.elementsEqual(bytes) ? decoded : name
    }

    /// What a Mac's disk compares file names by, unless it's formatted case-sensitive: case and Unicode
    /// normalization don't count.
    static func diskKey(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.lowercased()
    }

    /// A collection's name in a JSON or CSV file's name: as it is, except `/` (`%2F`) and `%` (`%25`), which a file
    /// name can't hold or which would make the escaping ambiguous, a mark joined to them or not.
    static func plainName(_ name: String) -> String {
        let escaped = ScalarText.replacing("/", with: "%2F", in: ScalarText.replacing("%", with: "%25", in: name))
        return escaped.isEmpty ? "documents" : escaped
    }
}

extension String {
    fileprivate func leftPadded(to width: Int) -> String {
        count >= width ? self : String(repeating: "0", count: width - count) + self
    }
}

/// Collections that are really the server's own: `system.*`, which no job copies or exports as a collection.
enum SystemCollections {
    static func isSystem(_ name: String) -> Bool { name.hasPrefix("system.") }
}

extension MongoSession {
    /// Whether two sessions may reach the same deployment: the same session, or sessions sharing a server. A copy
    /// between them can't write to the collection it reads.
    func mayShareDeployment(with other: any MongoSession) -> Bool {
        if self === other { return true }
        return !Set(server.hosts).isDisjoint(with: other.server.hosts)
    }
}
