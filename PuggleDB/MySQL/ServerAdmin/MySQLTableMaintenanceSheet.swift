import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Table Maintenance sheet (Table ▸ Analyze Table…, Optimize Table…, Check Table…, Checksum Table…): the tables,
/// the operation and its options (keeping ANALYZE and OPTIMIZE out of the binary log, how thoroughly CHECK looks,
/// whether CHECKSUM reads every row), the exact statement with Copy SQL, and Run; then what the server said for each
/// table. ANALYZE and OPTIMIZE change things, so a production connection asks first (OPTIMIZE by typing its name, as
/// it rebuilds every table); they're refused on read-only connections and Amazon Aurora readers.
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

    /// The sheet being shown, for the self-tests.
    static weak var shown: MySQLMaintenanceState?

    let connection: RelationalOpenConnection
    let tables: [RelationalObjectRef]
    var operation: Operation { didSet { if operation != oldValue { results = nil; problem = nil } } }
    var local = false
    var checkOption: MySQLCheckOption = .standard
    var extendedChecksum = false
    private(set) var isRunning = false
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
        case .analyze: .analyze
        case .optimize: .optimize
        case .check: .check(checkOption)
        case .checksum: .checksum(extended: extendedChecksum)
        }
    }

    var statement: String { MySQLTableMaintenance.statement(kitOperation, tables: tables, local: local && offersLocal) }

    /// Whether the operation can keep out of the binary log.
    var offersLocal: Bool { operation == .analyze || operation == .optimize }

    /// The statement as the preview shows it, with what to know about it.
    var preview: MySQLServerAdminChange {
        MySQLServerAdminChange(statements: [statement], notes: notes)
    }

    var notes: [String] {
        switch operation {
        case .analyze:
            ["ANALYZE TABLE reads each table’s key distribution again, so the optimizer’s estimates follow the data. InnoDB samples pages, so it’s quick."]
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
        return MySQLTableMaintenance.problems(kitOperation, tables: tables, server: server, isReadOnly: connection.isReadOnly)
    }

    var areaRefusal: String? { kitOperation.changesServer ? MySQLServerAccess.of(connection).refusal(.maintenance) : nil }

    var canRun: Bool { !isRunning && problems.isEmpty && areaRefusal == nil && connection.mySQLSession != nil }

    var title: String {
        tables.count == 1 ? "\(operation.rawValue) \(tables[0].name)" : "\(operation.rawValue) \(MySQLServerText.plural(tables.count, "table"))"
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
                : "OPTIMIZE TABLE rebuilds every table it names."
            guard await controller.confirm(risk, on: connection, title: "\(title)?", message: message, action: self.operation.rawValue) else { return }
        }
        isRunning = true
        problem = nil
        defer { isRunning = false }
        do {
            results = try await MySQLTableMaintenance.run(operation, tables: tables, local: local && offersLocal, session: session)
            onDone?()
        } catch {
            if error is CancellationError { return }
            if connection.noteFailure(error) { return }
            problem = MySQLServerText.message(error)
        }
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
                Text(state.tables.map { "\($0.database).\($0.name)" }.joined(separator: ", "))
                    .font(.code(11.5)).foregroundStyle(Theme.textSecondary).lineLimit(3).textSelection(.enabled)
                Group {
                    switch state.operation {
                    case .analyze, .optimize:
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
                Button(state.results == nil ? "Cancel" : "Close") { state.close() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(state.isRunning)
                Button(state.results == nil ? state.operation.rawValue : "\(state.operation.rawValue) Again") { Task { await state.run() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!state.canRun)
            }
            .padding(14)
        }
        .frame(width: 640)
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
