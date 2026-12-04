import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Table Maintenance sheet (Table ▸ Analyze Table…, Optimize Table…, Check Table…, Checksum Table…): the connection
/// it runs on and the tables, the operation and its options (keeping ANALYZE and OPTIMIZE out of the binary log, a table's histograms made or
/// dropped for the columns chosen, how thoroughly CHECK looks, whether CHECKSUM reads every row), the exact statement
/// with Copy SQL, and Run; then what the server said for each table. ANALYZE and OPTIMIZE change things, so a
/// production connection asks first (OPTIMIZE by typing its name, as it rebuilds every table); they're refused on
/// read-only connections and Amazon Aurora readers.
@MainActor
@Observable
final class MySQLMaintenanceState {
    enum Operation: String, CaseIterable, Identifiable {
        case analyze = "Analyze"
        case optimize = "Optimize"
        case check = "Check"
        case checksum = "Checksum"
        var id: Self { self }
    }

    /// What Analyze does: the key statistics, or a table's histograms (ANALYZE TABLE … UPDATE or DROP HISTOGRAM).
    enum AnalyzeKind: String, CaseIterable, Identifiable {
        case keys = "Key statistics"
        case updateHistograms = "Make or update histograms"
        case dropHistograms = "Drop histograms"
        var id: Self { self }
    }

    /// The sheet being shown, for the self-tests.
    static weak var shown: MySQLMaintenanceState?

    let connection: RelationalOpenConnection
    let tables: [RelationalObjectRef]
    var operation: Operation { didSet { if operation != oldValue { results = nil; problem = nil } } }
    var local = false
    var checkOption: MySQLCheckOption = .standard
    var extendedChecksum = false
    var analyzeKind: AnalyzeKind = .keys {
        didSet {
            guard analyzeKind != oldValue else { return }
            results = nil
            problem = nil
            if analyzeKind != .keys { loadColumns() }
        }
    }
    /// The columns histograms are made or dropped for.
    var histogramColumns: Set<String> = []
    /// The histograms' bucket count as typed; empty leaves it to MySQL (100).
    var buckets = ""
    /// The table's columns, once read, for the histogram choices.
    private(set) var columns: [String]?
    private(set) var columnsProblem: String?
    private(set) var isRunning = false
    /// Stop was clicked: the server is stopping the statement.
    private(set) var isStopping = false
    @ObservationIgnored private var running: Task<[MySQLMaintenanceMessage], any Error>?
    private(set) var results: [MySQLMaintenanceMessage]?
    private(set) var problem: String?
    @ObservationIgnored var onDone: (() -> Void)?
    @ObservationIgnored var close: () -> Void = {}
    @ObservationIgnored weak var window: NSWindow?

    init(connection: RelationalOpenConnection, tables: [RelationalObjectRef], operation: Operation) {
        self.connection = connection
        self.tables = tables
        self.operation = operation
    }

    var kitOperation: MySQLMaintenanceOperation {
        switch operation {
        case .analyze:
            switch analyzeKind {
            case .keys: .analyze
            case .updateHistograms: .updateHistogram(columns: chosenColumns, buckets: Int(buckets.trimmingCharacters(in: .whitespaces)))
            case .dropHistograms: .dropHistogram(columns: chosenColumns)
            }
        case .optimize: .optimize
        case .check: .check(checkOption)
        case .checksum: .checksum(extended: extendedChecksum)
        }
    }

    var statement: String {
        // MariaDB writes histograms as statistics of its own (PERSISTENT FOR COLUMNS, sized by histogram_size).
        MySQLTableMaintenance.statement(kitOperation, tables: tables, local: local && offersLocal, server: connection.isMariaDB ? connection.mySQLServerInfo : nil)
    }

    /// The histogram columns chosen, in the table's order.
    var chosenColumns: [String] { (columns ?? histogramColumns.sorted()).filter(histogramColumns.contains) }

    /// Whether Analyze works on histograms.
    var isHistogram: Bool { operation == .analyze && analyzeKind != .keys }

    /// Reads the table's columns for the histogram choices, once (histograms are for one table at a time).
    func loadColumns() {
        guard columns == nil, tables.count == 1, let session = connection.session, let catalog = connection.dialect?.catalog else { return }
        let table = tables[0]
        Task {
            do {
                columns = try await catalog.columns(of: table, session: session).map(\.name)
                columnsProblem = nil
            } catch {
                columnsProblem = MySQLServerText.message(error)
            }
        }
    }

    /// Whether the operation can keep out of the binary log.
    var offersLocal: Bool { operation == .analyze || operation == .optimize }

    /// The statement as the preview shows it, with what to know about it.
    var preview: MySQLServerAdminChange {
        MySQLServerAdminChange(statements: [statement], notes: notes)
    }

    var notes: [String] {
        switch operation {
        case .analyze:
            switch analyzeKind {
            case .keys:
                ["ANALYZE TABLE reads each table’s key distribution again, so the optimizer’s estimates follow the data. InnoDB samples pages, so it’s quick."]
            case .updateHistograms where connection.isMariaDB:
                ["ANALYZE TABLE … PERSISTENT FOR COLUMNS reads the columns’ values and keeps their statistics with a histogram of how they’re spread (mysql.column_stats), so the optimizer can estimate conditions on columns without an index. It replaces a column’s statistics; the size is histogram_size for this statement alone, or the server’s own when it’s left empty."]
            case .dropHistograms where connection.isMariaDB:
                ["Collecting the columns’ statistics again with histogram_size 0 keeps them without a histogram, and the optimizer goes back to its own guesses for how the columns’ values are spread."]
            case .updateHistograms:
                ["UPDATE HISTOGRAM reads the columns’ values and keeps how they’re spread (information_schema.COLUMN_STATISTICS), so the optimizer can estimate conditions on columns without an index. It replaces a column’s histogram, and without a bucket count MySQL makes 100."]
            case .dropHistograms:
                ["DROP HISTOGRAM removes the columns’ histograms, and the optimizer goes back to its own guesses for them."]
            }
        case .optimize:
            ["OPTIMIZE TABLE rebuilds each InnoDB table to reclaim its free space and analyzes it. It copies the table, which can take a long time on a big one, and blocks writes briefly at its start and end."]
        case .check:
            ["CHECK TABLE looks for errors in each table and its indexes; it only reads."]
        case .checksum:
            ["CHECKSUM TABLE reads every row to compute a checksum, for comparing copies of a table; it only reads."]
        }
    }

    var problems: [String] {
        guard let server = connection.mySQLServerInfo else { return [mySQLServerNotConnected] }
        var problems = MySQLTableMaintenance.problems(kitOperation, tables: tables, server: server, isReadOnly: connection.isReadOnly)
        let typed = buckets.trimmingCharacters(in: .whitespaces)
        if isHistogram, analyzeKind == .updateHistograms, !typed.isEmpty, Int(typed) == nil {
            problems.append(connection.isMariaDB ? "The histogram size is a whole number from 1 to 255, or empty for the server’s own histogram_size."
                                                 : "The number of buckets is a whole number from 1 to 1,024, or empty for MySQL’s 100.")
        }
        return problems
    }

    var areaRefusal: String? { kitOperation.changesServer ? MySQLServerAccess.of(connection).refusal(.maintenance) : nil }

    var canRun: Bool { !isRunning && problems.isEmpty && areaRefusal == nil && connection.mySQLSession != nil }

    /// The sheet's header (and the confirmation's question): the operation and the tables, short enough to show whole
    /// beside the operation picker.
    var title: String {
        tables.count == 1 ? "\(operation.rawValue) \(tables[0].name)" : "\(operation.rawValue) \(MySQLServerText.plural(tables.count, "table"))"
    }

    /// The Run button's title, and the confirmation's: what's done, histograms named.
    var actionTitle: String {
        isHistogram ? (analyzeKind == .updateHistograms ? "Update Histograms" : "Drop Histograms") : operation.rawValue
    }

    /// Runs the statement and keeps what the server said for each table.
    func run() async {
        guard canRun, let session = connection.mySQLSession else { return }
        let operation = kitOperation
        if operation.changesServer, connection.isProduction || self.operation == .optimize,
           let controller = window?.windowController as? RelationalWindowController
            ?? connection.workspace?.hostWindow?.windowController as? RelationalWindowController {
            let risk: RelationalChangeRisk = self.operation == .optimize ? .bulk : .edit
            let message = connection.isProduction ? "“\(connection.name)” is a production connection: \(title.lowercased()) runs there as soon as you go ahead."
                : "OPTIMIZE TABLE rebuilds every table it names on “\(connection.name)”."
            guard await controller.confirm(risk, on: connection, title: "\(title)?", message: message, action: actionTitle) else { return }
        }
        isRunning = true
        problem = nil
        let local = local && offersLocal
        let running = Task { try await MySQLTableMaintenance.run(operation, tables: tables, local: local, session: session) }
        self.running = running
        defer {
            isRunning = false
            isStopping = false
            self.running = nil
        }
        do {
            results = try await running.value
            onDone?()
        } catch {
            if isStopping, error is CancellationError {
                problem = RelationalChange.Failure.stopped(at: nil, of: 1, applied: nil, rolledBack: false)
                return
            }
            if Task.isCancelled { return }
            // Nothing says whether the server finished: the sheet says that rather than go quiet.
            problem = connection.noteFailure(error) || error is CancellationError
                ? "The connection was lost while the statement ran, so PuggleDB doesn’t know whether the server finished it." : MySQLServerText.message(error)
        }
    }

    /// Stop: the server is asked to stop the statement.
    func stop() {
        guard isRunning, !isStopping else { return }
        isStopping = true
        running?.cancel()
    }

    func present(over window: NSWindow?) {
        self.window = window
        Self.shown = self
        RelationalSheet.present("Table Maintenance", over: window) { closer in
            self.close = { [weak self] in
                closer.close()
                if Self.shown === self { Self.shown = nil }
            }
            return MySQLMaintenanceSheet(state: self)
        }
    }
}

/// The Table Maintenance sheet.
struct MySQLMaintenanceSheet: View {
    @Bindable var state: MySQLMaintenanceState

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "wrench.and.screwdriver").foregroundStyle(Theme.accent)
                    Text(state.title).font(.db(15, .bold)).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Picker("Operation", selection: $state.operation) {
                        ForEach(MySQLMaintenanceState.Operation.allCases) { operation in Text(operation.rawValue).tag(operation) }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                    .disabled(state.isRunning)
                    .accessibilityLabel("Operation")
                }
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        ColorDot(color: Theme.connectionColor(state.connection.color), size: 8)
                        Text(state.connection.name).font(.db(12)).foregroundStyle(Theme.textPrimary).lineLimit(1)
                        if state.connection.isProduction {
                            ProductionCapsule(help: "A production server: changes are confirmed before they’re made")
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("On the connection \(state.connection.name)" + (state.connection.isProduction ? ", a production connection" : ""))
                    Text(state.tables.map { "\($0.database).\($0.name)" }.joined(separator: ", "))
                        .font(.code(11.5)).foregroundStyle(Theme.textSecondary).lineLimit(3).textSelection(.enabled)
                }
                Group {
                    switch state.operation {
                    case .analyze:
                        Picker("Analyze", selection: $state.analyzeKind) {
                            ForEach(MySQLMaintenanceState.AnalyzeKind.allCases) { kind in Text(kind.rawValue).tag(kind) }
                        }
                        .fixedSize()
                        if state.isHistogram { histogramChoices }
                        Toggle("Keep it out of the binary log, so replicas don’t repeat it (NO_WRITE_TO_BINLOG)", isOn: $state.local)
                            .toggleStyle(.checkbox)
                    case .optimize:
                        Toggle("Keep it out of the binary log, so replicas don’t repeat it (NO_WRITE_TO_BINLOG)", isOn: $state.local)
                            .toggleStyle(.checkbox)
                    case .check:
                        Picker("Look", selection: $state.checkOption) {
                            ForEach(MySQLCheckOption.allCases, id: \.self) { option in Text(option.displayName).tag(option) }
                        }
                        .fixedSize()
                    case .checksum:
                        Toggle("Read every row (EXTENDED)", isOn: $state.extendedChecksum).toggleStyle(.checkbox)
                    }
                }
                .font(.db(12))
                .disabled(state.isRunning)
                MySQLServerScriptPreview(change: state.preview, connection: state.connection)
                ForEach(state.problems, id: \.self) { problem in
                    MySQLServerProblemBox(text: problem, symbol: "exclamationmark.circle.fill", color: Theme.warning)
                }
                if let refusal = state.areaRefusal {
                    MySQLServerProblemBox(text: refusal, symbol: "lock.fill", color: Theme.warning)
                }
                if let problem = state.problem {
                    MySQLServerProblemBox(text: problem)
                }
                if let results = state.results {
                    resultList(results)
                }
            }
            .padding(18)
            Divider()
            HStack {
                Spacer()
                if state.isRunning { ProgressView().controlSize(.small) }
                RelationalStopOrCancel(isRunning: state.isRunning, isStopping: state.isStopping, title: state.results == nil ? "Cancel" : "Close",
                                       stop: { state.stop() }, cancel: { state.close() })
                Button(state.results == nil ? state.actionTitle : "\(state.actionTitle) Again") { Task { await state.run() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!state.canRun)
            }
            .padding(14)
        }
        .frame(width: 640)
    }

    /// The columns to make or drop histograms for, and (making them) how many buckets.
    @ViewBuilder private var histogramChoices: some View {
        if let columns = state.columns {
            VStack(alignment: .leading, spacing: 4) {
                Text("Columns").font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), alignment: .leading)], alignment: .leading, spacing: 4) {
                        ForEach(columns, id: \.self) { column in
                            Toggle(column, isOn: Binding(get: { state.histogramColumns.contains(column) },
                                                         set: { on in if on { state.histogramColumns.insert(column) } else { state.histogramColumns.remove(column) } }))
                                .toggleStyle(.checkbox)
                                .font(.code(11.5))
                                .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 96)
            }
        } else if let problem = state.columnsProblem {
            MySQLServerProblemBox(text: problem)
        } else if state.tables.count == 1 {
            ProgressView().controlSize(.small)
        }
        if state.analyzeKind == .updateHistograms, state.connection.isMariaDB {
            // MariaDB sizes a histogram with histogram_size, for the statement alone.
            HStack(spacing: 6) {
                Text("Histogram size")
                TextField("The server’s", text: $state.buckets)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 90)
                    .accessibilityLabel("Histogram size, from 1 to 255")
                Text("histogram_size, from 1 to 255").foregroundStyle(Theme.textSecondary)
            }
        } else if state.analyzeKind == .updateHistograms {
            HStack(spacing: 6) {
                Text("Buckets")
                TextField("100", text: $state.buckets)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 70)
                    .accessibilityLabel("Buckets, from 1 to 1,024")
                Text("from 1 to 1,024").foregroundStyle(Theme.textSecondary)
            }
        }
    }

    private func resultList(_ messages: [MySQLMaintenanceMessage]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("What the server said").font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
                Spacer()
                Button {
                    MySQLServerText.copy(messages.map { [$0.table, $0.operation, $0.type, $0.checksum ?? $0.text].joined(separator: "\t") }.joined(separator: "\n"))
                } label: {
                    Label("Copy", systemImage: "doc.on.doc").font(.db(11))
                }
                .buttonStyle(.borderless)
                .help("Copy the results")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(messages) { message in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Image(systemName: message.isError ? "xmark.octagon.fill" : message.type.lowercased() == "warning" ? "exclamationmark.triangle.fill"
                                    : "checkmark.circle.fill")
                                .foregroundStyle(message.isError ? Theme.danger : message.type.lowercased() == "warning" ? Theme.warning : Theme.success)
                                .accessibilityLabel(message.type)
                            Text(message.table).font(.code(11.5)).lineLimit(1)
                            Text(message.checksum.map { "Checksum \($0)" } ?? message.text).font(.db(12)).foregroundStyle(Theme.textSecondary)
                                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 150)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.bar))
    }
}
