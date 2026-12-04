import AppKit
import Observation
import PuggleDBKit

// MARK: - Messages

/// One line (or two) of a console's Messages: what the server said, in the kind's own form ("Msg 208, Level 16, State 1,
/// Line 3" over its text), a count ("(3 rows affected)"), PRINT output, or a note from PuggleDB.
struct RelationalConsoleMessage: Identifiable, Equatable {
    enum Kind: Equatable {
        /// PRINT output and information: the server's text as it is.
        case text
        /// A statement failed, or the run couldn't go on.
        case error
        /// "(3 rows affected)".
        case count
        /// PuggleDB's own: a script command skipped, the loop of a batch run several times, where the script stopped.
        case note
        /// "Commands completed successfully."
        case success
        /// "Completion time: …".
        case completion
    }

    let id = UUID()
    var kind: Kind
    /// The line above the text: an error's number and place; nil for a message that's only its text.
    var header: String?
    var text: String
    /// The script's line the header names, so clicking it goes there; nil when it names none.
    var line: Int?
}

// MARK: - Results

/// One result set of a run, as it streams in: "Batch 2 · Result 1" ("Statement 2 · Result 1" in MySQL), its columns, the
/// rows kept so far, and the shared grid that shows them. The rows past the console's cap aren't kept unless the person
/// asks for them all.
@Observable
final class RelationalConsoleResult: Identifiable {
    let id = UUID()
    /// Which batch of the run it came from, and which of that batch's results it is, from 1.
    let batch: Int
    let number: Int
    /// The batch's text as it was sent, for exporting the rows again or opening them in a table.
    let batchText: String
    let columns: [RelationalColumn]
    /// The rows kept, in the order they came. Views follow `rowCount` and the grid rather than these, which change many
    /// times a second while rows stream.
    @ObservationIgnored private(set) var rows: [RelationalRow] = []
    /// Cells cut short as they were read.
    @ObservationIgnored private(set) var truncatedCells: Set<RelationalCellIndex> = []
    /// Every row the server sent, those not kept included.
    private(set) var rowCount = 0
    /// The result set ended.
    private(set) var isFinished = false
    /// Rows past the cap weren't kept: the person chose Stop, or the run was stopped.
    private(set) var isCut = false
    /// What the server said once it ended: "(47 rows affected)".
    private(set) var summary = ""
    /// The rows as the grid shows them: its selection, layout, copies and value viewer.
    @ObservationIgnored let grid = RelationalResultsGridModel()
    /// The rows the grid was last given, so it's told only about rows that are new.
    @ObservationIgnored private var shownCount = -1
    /// What the kind calls a batch: "batch", "statement".
    private let unit: String

    init(batch: Int, number: Int, batchText: String, columns: [RelationalColumn], dialect: (any RelationalDialect)?, unit: String) {
        self.batch = batch
        self.unit = unit
        self.number = number
        self.batchText = batchText
        self.columns = columns
        if let dialect {
            grid.values = dialect.values
            grid.dialect = dialect
        }
        // The grid first gets the columns with rows (`showRows`), so it sizes them to what they hold.
    }

    var title: String { "\(unit.capitalized) \(batch) · Result \(number)" }

    /// "47 rows", "10,000 of 25,310 rows" when they weren't all kept, "1,200 rows so far" while they stream.
    var rowsReadout: String {
        let total = RelationalConsoleText.rows(rowCount)
        if isCut { return "\(rows.count.formatted()) of \(total)" }
        return isFinished ? total : total + " so far"
    }

    /// Adds a batch of rows: kept while `keeping`, else only counted.
    func add(_ batch: RelationalRowBatch, keeping: Bool) {
        if keeping {
            let offset = rows.count
            truncatedCells.formUnion(batch.truncatedCells.map { RelationalCellIndex(row: $0.row + offset, column: $0.column) })
            rows += batch.rows
        } else if !batch.rows.isEmpty {
            isCut = true
        }
        rowCount += batch.rows.count
    }

    /// The result set ended: the server's count (rows a cap kept back included) and what it said.
    func finish(rowCount: Int?, summary: String) {
        if let rowCount, rowCount > self.rowCount { self.rowCount = rowCount }
        if self.rowCount > rows.count { isCut = true }
        self.summary = summary
        isFinished = true
        showRows()
    }

    /// The run stopped before the result set ended.
    func stopped() {
        if !isFinished {
            isFinished = true
            if rowCount > rows.count { isCut = true }
        }
        showRows()
    }

    /// Gives the grid the rows that came since it was last told (while streaming, a few times a second).
    func showRows() {
        guard shownCount != rows.count else { return }
        shownCount = rows.count
        grid.show(columns, rows: rows, truncatedCells: truncatedCells)
    }

    /// Puts a value in place of a grid row's cell (a cut value read whole): the row is found by its values, since the
    /// grid may have sorted its rows.
    func replace(row: Int, column: Int, value: String?) -> Int? {
        guard grid.rows.indices.contains(row) else { return nil }
        let shown = grid.rows[row].values
        guard let index = rows.firstIndex(of: shown), rows[index].indices.contains(column) else { return nil }
        rows[index][column] = value
        truncatedCells.remove(RelationalCellIndex(row: index, column: column))
        grid.sortIndicators = []
        shownCount = -1
        showRows()
        return index
    }

    /// The rows selected in the grid, else every row kept, with the columns shown, for copying and exporting.
    func selectedOrAll() -> (columns: [RelationalColumn], rows: [RelationalRow]) {
        grid.shownValues(rows: grid.selectedRows.isEmpty ? IndexSet(rows.indices) : grid.selectedRows)
    }
}

/// What a console's run produced, in the order it came: its messages and results, interleaved as Results as Text shows
/// them.
enum RelationalConsoleEntry: Equatable {
    case message(UUID)
    case result(UUID)
}

/// How a run went, for the console's status bar.
struct RelationalConsoleRunSummary: Equatable {
    enum Outcome: Equatable {
        case succeeded
        case failed
        case stopped
    }

    var outcome: Outcome
    var elapsed: Duration
    /// Rows the run's result sets had.
    var rows: Int

    /// "Query executed successfully.", as the status bar says it.
    var sentence: String {
        switch outcome {
        case .succeeded: "Query executed successfully."
        case .failed: "Query completed with errors."
        case .stopped: "Query was canceled."
        }
    }
}

/// The rows past which a result's rows wait for the person: the console asks whether to fetch them all or stop.
struct RelationalConsoleFetchPause: Equatable {
    let result: UUID
    let title: String
    let kept: Int
}

// MARK: - Client statistics

/// One run's client statistics: a trial, as Client Statistics compares them.
struct RelationalConsoleTrial: Identifiable, Equatable {
    let id = UUID()
    /// Its number in the console: Trial 1, Trial 2…
    let number: Int
    /// When it ran.
    let time: Date
    let counters: RelationalClientCounters
}

/// A row of Client Statistics: a figure from each trial, how it's written, and whether more is better.
struct RelationalConsoleStatistic: Identifiable {
    let section: String
    let title: String
    let value: (RelationalClientCounters) -> Double
    /// Times are written in milliseconds.
    let isTime: Bool

    var id: String { section + "." + title }

    /// The rows, in sections, as Client Statistics shows them.
    static let all: [RelationalConsoleStatistic] = [
        RelationalConsoleStatistic(section: "Statements", title: "INSERT, UPDATE, DELETE and MERGE statements", value: { Double($0.changeStatements) }, isTime: false),
        RelationalConsoleStatistic(section: "Statements", title: "Rows they changed", value: { Double($0.rowsChanged) }, isTime: false),
        RelationalConsoleStatistic(section: "Statements", title: "SELECT statements", value: { Double($0.selectStatements) }, isTime: false),
        RelationalConsoleStatistic(section: "Statements", title: "Rows they returned", value: { Double($0.rowsSelected) }, isTime: false),
        RelationalConsoleStatistic(section: "Statements", title: "Transactions", value: { Double($0.transactions) }, isTime: false),
        RelationalConsoleStatistic(section: "Network", title: "Round trips to the server", value: { Double($0.roundTrips) }, isTime: false),
        RelationalConsoleStatistic(section: "Network", title: "Packets sent", value: { Double($0.packetsSent) }, isTime: false),
        RelationalConsoleStatistic(section: "Network", title: "Packets received", value: { Double($0.packetsReceived) }, isTime: false),
        RelationalConsoleStatistic(section: "Network", title: "Bytes sent", value: { Double($0.bytesSent) }, isTime: false),
        RelationalConsoleStatistic(section: "Network", title: "Bytes received", value: { Double($0.bytesReceived) }, isTime: false),
        RelationalConsoleStatistic(section: "Time (ms)", title: "Time on this Mac", value: { $0.clientTime.consoleMilliseconds }, isTime: true),
        RelationalConsoleStatistic(section: "Time (ms)", title: "Time waiting for the server", value: { $0.serverTime.consoleMilliseconds }, isTime: true),
        RelationalConsoleStatistic(section: "Time (ms)", title: "Total time", value: { $0.totalTime.consoleMilliseconds }, isTime: true),
    ]

    /// A figure as the grid writes it: whole numbers with separators, times to a tenth of a millisecond when small.
    func text(_ value: Double) -> String {
        if isTime, value < 10, value != value.rounded() { return value.formatted(.number.precision(.fractionLength(1))) }
        return Int(value.rounded()).formatted()
    }
}

extension Duration {
    /// The duration in milliseconds.
    var consoleMilliseconds: Double {
        Double(components.seconds) * 1000 + Double(components.attoseconds) / 1e15
    }
}

// MARK: - Text

/// How a console words and lays out what it shows.
enum RelationalConsoleText {
    /// "00:00:02", as the status bar counts a run's time.
    static func clock(_ duration: Duration) -> String {
        let seconds = Int(duration.components.seconds)
        return String(format: "%02d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
    }

    /// "Completion time: Nov 30, 2026 at 9:45:07 PM": when a run finished, written as this Mac writes a date and a time
    /// (its language, region and clock settings), in its time zone.
    static func completionTime(_ date: Date) -> String {
        "Completion time: " + date.formatted(date: .abbreviated, time: .standard)
    }

    /// A result as Results as Text writes it: the column names, a line of dashes under each, the rows (NULL as NULL),
    /// a blank line and the count. Each column is as wide as its name or its longest value, at most `width` characters;
    /// longer values are cut with "…". With a `separator` (a tab, a comma) the columns aren't lined up: the names, then
    /// the rows, their values between the separators (quoted when they hold one, a quote or a line break).
    static func table(_ result: RelationalConsoleResult, width: Int, separator: String? = nil, values: any RelationalValueSemantics) -> String {
        let limit = max(width, 1)
        let names = result.columns.map { $0.name.isEmpty ? "(No column name)" : $0.name }
        let cells: [[String]] = result.rows.map { row in
            result.columns.indices.map { index in
                guard row.indices.contains(index), let text = row[index] else { return "NULL" }
                let shown = values.display(text, type: result.columns[index].type, limit: limit)
                return shown.count > limit ? String(shown.prefix(limit - 1)) + "…" : shown
            }
        }
        var lines: [String]
        if let separator {
            func field(_ text: String) -> String {
                // A quote or a separator with a mark joined to it counts, as a CSV reader sees them apart.
                guard text.unicodeScalars.contains(where: { $0 == "\"" || separator.unicodeScalars.contains($0) }) || text.contains(where: \.isNewline) else {
                    return text
                }
                return "\"" + ScalarText.doubling("\"", in: text) + "\""
            }
            lines = [names.map(field).joined(separator: separator)] + cells.map { $0.map(field).joined(separator: separator) }
        } else {
            let widths = names.indices.map { index in
                min(limit, max(names[index].count, cells.lazy.map { $0[index].count }.max() ?? 0))
            }
            func pad(_ text: String, _ width: Int) -> String {
                let cut = text.count > width ? String(text.prefix(max(width - 1, 0))) + "…" : text
                return cut + String(repeating: " ", count: max(width - cut.count, 0))
            }
            lines = [zip(names, widths).map { pad($0, $1) }.joined(separator: " ")]
            lines.append(widths.map { String(repeating: "-", count: $0) }.joined(separator: " "))
            for row in cells { lines.append(zip(row, widths).map { pad($0, $1) }.joined(separator: " ")) }
            lines = lines.map { $0.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression) }
        }
        if result.isCut {
            lines.append("")
            lines.append("(\(result.rows.count.formatted()) of \(result.rowCount.formatted()) rows kept)")
        }
        return lines.joined(separator: "\n")
    }

    /// "1 row", "3 rows".
    static func rows(_ count: Int) -> String {
        "\(count.formatted()) \(count == 1 ? "row" : "rows")"
    }
}
