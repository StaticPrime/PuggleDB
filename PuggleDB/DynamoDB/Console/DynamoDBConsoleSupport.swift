import Foundation
import Observation
import PuggleDBKit

// MARK: - Output

/// One entry in a PartiQL console's Output: a statement and what came of it (what it read or did, how long it took, the
/// capacity it used, a warning that it read a whole table), or a note from PuggleDB.
struct DynamoDBConsoleLogEntry: Identifiable, Equatable {
    enum Status: Equatable {
        /// Still running.
        case running
        /// Ran: what it read or did ("3 items", "Done").
        case succeeded(String)
        /// DynamoDB refused it: its words, and its error code.
        case failed(String, code: String?)
        /// Stopped before it finished.
        case stopped
        /// Never sent, and why (a read-only connection, a batch of reads and writes).
        case refused(String)
        /// Part of a transaction DynamoDB cancelled for another statement: nothing of it was applied.
        case notApplied
        /// A note from PuggleDB.
        case note
    }

    let id = UUID()
    let time: Date
    /// The statement's first line, or the note.
    var text: String
    /// The statement's line in the script, when it came from there.
    var line: Int?
    var status: Status
    var duration: Duration?
    /// Lines under it: a warning that it reads a whole table, the capacity it used, the item a failed condition found.
    var details: [String] = []
    /// The lines among `details` that are warnings, by index.
    var warnings: Set<Int> = []
    /// The result tabs its items went to.
    var resultTitles: [String] = []
    /// Bumped whenever the entry changes, so Output redraws it.
    var revision = 0
}

// MARK: - Results

/// A statement's items, in a result tab under the editor: the pages read so far, shown in a read-only grid (`grid`), or
/// as items in the tree or as JSON (`list`, the views a table's tab shows its items in). A SELECT whose last page came
/// with a NextToken has more: Load More sends the same statement and parameters with it for the next page.
@MainActor
@Observable
final class DynamoDBConsoleResult: Identifiable {
    /// How the items are shown.
    enum Presentation: String, CaseIterable, Identifiable {
        case grid = "Grid"
        case tree = "Tree"
        case json = "JSON"
        case dynamoDBJSON = "DynamoDB JSON"

        var id: String { rawValue }
    }

    let id = UUID()
    let title: String
    /// The statement as it was sent (without comments), and its parameters, to read the next page.
    let statement: String
    let parameters: [DynamoDBValue]
    /// The consistent-read setting it was sent with.
    let consistentRead: Bool?
    /// The table it read, for completions and copied INSERTs; nil for a batch or a transaction over several.
    let table: String?
    /// The key attributes, partition key first, put first in the grid.
    let keys: [String]
    private(set) var items: [DynamoDBItem] = []
    /// The token for the next page; nil once there's none.
    private(set) var nextToken: String?
    /// Requests sent for it so far.
    private(set) var pagesRead = 0
    /// The capacity its requests used, in all, when DynamoDB said.
    private(set) var capacityUnits: Double?
    var presentation: Presentation = .grid
    var isLoadingMore = false
    var loadError: String?
    @ObservationIgnored let grid = DynamoDBResultsGridModel()
    /// The items for the Tree and JSON views, read-only.
    @ObservationIgnored let list = DynamoDBItemList()

    init(title: String, statement: String, parameters: [DynamoDBValue], consistentRead: Bool?, table: String?, keys: [String]) {
        self.title = title
        self.statement = statement
        self.parameters = parameters
        self.consistentRead = consistentRead
        self.table = table
        self.keys = keys
        grid.useDynamoDB()
        list.show([], keyNames: keys)
    }

    /// Adds a page's items, with the token for the next and the capacity it used.
    func append(_ more: [DynamoDBItem], nextToken: String?, capacity: Double?) {
        items += more
        self.nextToken = nextToken
        pagesRead += 1
        if let capacity { capacityUnits = (capacityUnits ?? 0) + capacity }
        grid.show(DynamoDBItemColumns(items: items, keys: keys), table: table)
        list.show(items)
    }

    var hasMore: Bool { nextToken != nil }

    /// "12 items", "First 100 items, more to load", "No items".
    var readout: String {
        let count = items.isEmpty ? "No items" : items.count == 1 ? "1 item" : "\(items.count.formatted()) items"
        let more = hasMore ? (items.isEmpty ? ", more to read" : ", more to load") : ""
        let capacity = capacityUnits.map { " · " + DynamoDBConsoleText.capacity($0) } ?? ""
        return count + more + capacity
    }

    /// The items as text: plain JSON or DynamoDB JSON, an item per element of an array.
    func text(_ presentation: Presentation) -> String {
        switch presentation {
        case .grid, .tree, .json: DynamoDBPlainJSON.text(.list(items.map { .map($0) }), pretty: true)
        case .dynamoDBJSON: "[\n" + items.map { DynamoDBJSON.text($0, pretty: true) }.joined(separator: ",\n") + "\n]"
        }
    }
}

// MARK: - Parameters

/// One `?` the Parameters sheet asks for: which statement it's in and its place there, and what it's remembered by.
struct DynamoDBParameterSlot: Hashable, Identifiable {
    /// The statement's place in the run, from 1, and how many statements in the run have parameters.
    var statement: Int
    var statementsWithParameters: Int
    /// Its place in the statement, from 1.
    var position: Int

    /// "?1", or "Statement 2 · ?1" when several statements have parameters.
    var label: String { statementsWithParameters > 1 ? "Statement \(statement) · ?\(position)" : "?\(position)" }
    /// What the value typed is remembered by: "?1", or "2:?1".
    var key: String { statementsWithParameters > 1 ? "\(statement):?\(position)" : "?\(position)" }
    var id: String { key }
}

// MARK: - Text

/// How the console words what it shows.
enum DynamoDBConsoleText {
    /// The statement's first line that says something (comments before it skipped), with "…" when there's more.
    static func firstLine(of statement: String) -> String {
        let lines = statement.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        let meaningful = lines.drop { $0.isEmpty || $0.hasPrefix("--") }
        guard let first = meaningful.first ?? lines.first else { return "" }
        let more = meaningful.count > 1
        let cut = first.count > 160 ? String(first.prefix(160)) + "…" : first
        return more && !cut.hasSuffix("…") ? cut + " …" : cut
    }

    /// "3 ms", "1.24 s", "2 min 5 s".
    static func duration(_ duration: Duration) -> String {
        let seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        if seconds < 0.001 { return "under 1 ms" }
        if seconds < 1 { return "\(Int((seconds * 1000).rounded())) ms" }
        if seconds < 60 { return String(format: "%.2f s", seconds) }
        let whole = Int(seconds.rounded())
        return "\(whole / 60) min \(whole % 60) s"
    }

    /// "0.5 capacity units", "1 capacity unit".
    static func capacity(_ units: Double) -> String {
        let text = units.formatted(.number.precision(.fractionLength(0...2)))
        return units == 1 ? "1 capacity unit" : "\(text) capacity units"
    }

    /// The capacity a request used in all, when DynamoDB said.
    static func units(_ capacity: [DynamoDBConsumedCapacity]) -> Double? {
        let units = capacity.compactMap(\.total.capacityUnits)
        return units.isEmpty ? nil : units.reduce(0, +)
    }

    /// "1 item", "3 items".
    static func items(_ count: Int) -> String {
        count == 1 ? "1 item" : "\(count.formatted()) items"
    }

    /// A result tab's name: the table (and index) a statement names, else its first word.
    static func resultTitle(for statement: DynamoDBPartiQLStatement) -> String {
        guard let table = statement.table else { return statement.kind.verb }
        return statement.index.map { table + "." + $0 } ?? table
    }

    /// What went wrong, in AWS's words where it gave them.
    static func message(_ error: any Error) -> String {
        DynamoDBOpenConnection.message(error)
    }
}
