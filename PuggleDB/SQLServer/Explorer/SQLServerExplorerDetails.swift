import Charts
import Observation
import PuggleDBKit
import SwiftUI

/// The Details pane's SQL Server sections: for the connection, what the server said about itself; for anything that
/// keeps extended properties (a database, schema, table, column, index, constraint, routine, user…), its description
/// (`MS_Description`) and its other properties, each editable, the T-SQL shown before it runs
/// (`SQLServerExtendedProperties`); and for a statistic or an index, its histogram and density vector
/// (`SQLServerStatistics`).
struct SQLServerExplorerDetails: View {
    let selection: RelationalTreeSelection
    let connection: RelationalOpenConnection
    weak var window: RelationalWindowController?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let node = selection.node {
                if Self.keepsProperties(node) {
                    SQLServerPropertiesSection(model: SQLServerPropertiesModel(node: node, connection: connection), window: window)
                        .id("properties\u{1F}" + node.id)
                }
                if let statistic = Self.statistic(of: node) {
                    SQLServerStatisticSection(model: SQLServerStatisticModel(name: statistic.name, object: statistic.object, connection: connection))
                        .id("statistic\u{1F}" + node.id)
                }
            } else if let server = connection.sqlServerInfo {
                RelationalDetailsSection(title: "SQL Server") {
                    RelationalPropertyGrid(rows: Self.facts(of: server))
                }
            }
        }
    }

    /// What the server said about itself, in rows.
    static func facts(of server: SQLServerServerInfo) -> [(String, String)] {
        var rows = [("Server", server.serverName + (server.instanceName.map { "\\" + $0 } ?? ""))]
        rows.append(("Version", ([server.productVersion, server.productLevel, server.updateLevel].compactMap { $0 }.filter { !$0.isEmpty }).joined(separator: " ")))
        rows.append(("Edition", server.edition))
        rows.append(("Engine", engineWords(server.engineEdition)))
        if !server.hostPlatform.isEmpty { rows.append(("Platform", server.hostPlatform)) }
        rows.append(("Collation", server.collation))
        rows.append(("Signed in as", server.login))
        rows.append(("Default database", server.defaultDatabase))
        rows.append(("Connection", (server.isEncrypted ? "Encrypted" : "Not encrypted") + ", TDS " + server.tdsVersion))
        return rows
    }

    private static func engineWords(_ edition: SQLServerEngineEdition) -> String {
        switch edition {
        case .standard: "Standard"
        case .enterprise: "Enterprise or Developer"
        case .express: "Express"
        case .sqlDatabase: "Azure SQL Database"
        case .managedInstance: "Azure SQL Managed Instance"
        default: "Other"
        }
    }

    /// Whether a node keeps extended properties: something in a database that has a name properties are kept under.
    static func keepsProperties(_ node: RelationalExplorerNode) -> Bool {
        guard node.database != nil, !node.isFolder else { return false }
        if SQLServerPropertyOwner(node: node) != nil { return true }
        if let target = node.target, SQLServerPropertyOwner(target) != nil { return true }
        switch SQLServerWindowController.explorerKind(of: node) {
        case .column?, .index?, .trigger?, .primaryKey?, .uniqueKey?, .foreignKey?, .checkConstraint?, .defaultConstraint?: return node.object != nil
        default: return false
        }
    }

    /// The statistic a node shows the histogram of: a statistic's own, or an index's (an index's statistics share its
    /// name).
    static func statistic(of node: RelationalExplorerNode) -> (name: String, object: RelationalObjectRef)? {
        guard let object = node.object else { return nil }
        switch SQLServerWindowController.explorerKind(of: node) {
        case .statistic?, .index?: return (node.values["name"] ?? node.target?.name ?? node.title, object)
        default: return nil
        }
    }
}

// MARK: Extended properties

/// A node's extended properties as read, the description being edited, and a property being added or changed.
@Observable
final class SQLServerPropertiesModel {
    let node: RelationalExplorerNode
    let connection: RelationalOpenConnection
    private(set) var owner: SQLServerPropertyOwner?
    private(set) var properties: [SQLServerExtendedProperty] = []
    private(set) var problem: String?
    private(set) var isLoading = false
    private(set) var isLoaded = false
    /// `MS_Description` as it's being edited.
    var description = ""
    /// The property whose value is being changed, and its new value; a new property's name and value.
    var editing: String?
    var editingValue = ""
    var isAdding = false
    var newName = ""
    var newValue = ""

    init(node: RelationalExplorerNode, connection: RelationalOpenConnection) {
        self.node = node
        self.connection = connection
    }

    var savedDescription: String { properties.first { $0.name == SQLServerExtendedProperties.descriptionName }?.value ?? "" }

    /// The properties other than the description.
    var others: [SQLServerExtendedProperty] { properties.filter { $0.name != SQLServerExtendedProperties.descriptionName } }

    /// Reads which object the properties are kept on (asking the server for a column's table or view), and the
    /// properties.
    func load() async {
        guard let session = connection.session else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            if owner == nil {
                if let owner = SQLServerPropertyOwner(node: node) ?? node.target.flatMap({ SQLServerPropertyOwner($0) }) {
                    self.owner = owner
                } else if let target = RelationalDetailsModel.commentTarget(of: node) {
                    owner = try await SQLServerExtendedProperties.owner(of: target, session: session)
                }
            }
            guard let owner else { return }
            properties = try await SQLServerExtendedProperties.properties(of: owner, session: session)
            description = savedDescription
            problem = nil
            isLoaded = true
        } catch is CancellationError {
            return
        } catch {
            if connection.noteFailure(error) { return }
            problem = OpenConnection.message(error)
        }
    }

    /// The review of setting a property (nil or empty removes it), or nil with the problem said.
    func review(_ name: String, to value: String?, title: String) -> RelationalChangeState? {
        guard let owner, let dialect = connection.dialect, let runner = RelationalExplorerChangeRunner(connection) else { return nil }
        do {
            let statement = try SQLServerExtendedProperties.statement(setting: name, to: value, on: owner)
            let state = RelationalChangeState(title: title, message: "On \(node.title), in \(owner.database).", actionTitle: "Save", connection: runner,
                                              change: RelationalChange(dialectStatements: [statement], mode: .together, database: owner.database, dialect: dialect))
            state.onDone = { [weak self] in
                guard let self else { return }
                editing = nil
                isAdding = false
                newName = ""
                newValue = ""
                Task { await self.load() }
            }
            return state
        } catch {
            problem = OpenConnection.message(error)
            return nil
        }
    }
}

private struct SQLServerPropertiesSection: View {
    @State var model: SQLServerPropertiesModel
    weak var window: RelationalWindowController?

    private var isWritable: Bool { !model.connection.isReadOnly && model.connection.session != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            RelationalDetailsSection(title: "Description") {
                if model.isLoaded {
                    TextEditor(text: $model.description)
                        .font(.db(12))
                        .frame(minHeight: 54, maxHeight: 120)
                        .scrollContentBackground(.hidden)
                        .padding(4)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.field))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.fieldBorder))
                        .disabled(!isWritable)
                        .accessibilityLabel("Description")
                    if model.description != model.savedDescription {
                        HStack {
                            Spacer()
                            Button("Revert") { model.description = model.savedDescription }
                                .controlSize(.small)
                            Button("Review SQL…") {
                                let text = model.description.trimmingCharacters(in: .whitespacesAndNewlines)
                                present(model.review(SQLServerExtendedProperties.descriptionName, to: text.isEmpty ? nil : text,
                                                     title: text.isEmpty ? "Remove the description of “\(model.node.title)”"
                                                         : "Save the description of “\(model.node.title)”"))
                            }
                            .controlSize(.small)
                            .disabled(!isWritable)
                        }
                    } else if model.connection.isReadOnly {
                        Text("The connection is read-only.").font(.db(11)).foregroundStyle(Theme.textTertiary)
                    }
                } else if let problem = model.problem {
                    Text(problem).font(.db(11)).foregroundStyle(Theme.danger).fixedSize(horizontal: false, vertical: true)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            if model.isLoaded {
                RelationalDetailsSection(title: "Extended Properties") {
                    if model.others.isEmpty, !model.isAdding {
                        Text("None besides its description.").font(.db(11.5)).foregroundStyle(Theme.textTertiary)
                    }
                    ForEach(model.others) { property in
                        propertyRow(property)
                    }
                    if model.isAdding {
                        addRow
                    } else {
                        Button {
                            model.isAdding = true
                        } label: {
                            Label("Add Property…", systemImage: "plus").font(.db(11.5))
                        }
                        .buttonStyle(.borderless)
                        .disabled(!isWritable)
                    }
                    if let problem = model.problem {
                        Text(problem).font(.db(11)).foregroundStyle(Theme.danger).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .task { if !model.isLoaded { await model.load() } }
    }

    @ViewBuilder
    private func propertyRow(_ property: SQLServerExtendedProperty) -> some View {
        if model.editing == property.name {
            VStack(alignment: .leading, spacing: 5) {
                Text(property.name).font(.db(11.5, .semibold)).foregroundStyle(Theme.textSecondary)
                TextField("Value", text: $model.editingValue, axis: .vertical).textFieldStyle(.roundedBorder).font(.db(12)).lineLimit(1...4)
                    .accessibilityLabel("Value of \(property.name)")
                HStack {
                    Spacer()
                    Button("Cancel") { model.editing = nil }.controlSize(.small)
                    Button("Review SQL…") {
                        present(model.review(property.name, to: model.editingValue, title: "Set “\(property.name)” on “\(model.node.title)”"))
                    }
                    .controlSize(.small)
                    .disabled(model.editingValue == (property.value ?? ""))
                }
            }
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(property.name).font(.db(11.5, .semibold)).foregroundStyle(Theme.textSecondary)
                    Text(property.value ?? "NULL").font(.db(12)).foregroundStyle(Theme.textPrimary).textSelection(.enabled).lineLimit(4)
                }
                Spacer(minLength: 4)
                IconButton(symbol: "pencil", help: "Change “\(property.name)”", size: 20, iconSize: 10) {
                    model.editingValue = property.value ?? ""
                    model.editing = property.name
                }
                .disabled(!isWritable)
                IconButton(symbol: "minus.circle", help: "Remove “\(property.name)”", size: 20, iconSize: 10) {
                    present(model.review(property.name, to: nil, title: "Remove “\(property.name)” from “\(model.node.title)”"))
                }
                .disabled(!isWritable)
            }
        }
    }

    private var addRow: some View {
        VStack(alignment: .leading, spacing: 5) {
            TextField("Name", text: $model.newName).textFieldStyle(.roundedBorder).font(.db(12)).accessibilityLabel("New property’s name")
            TextField("Value", text: $model.newValue, axis: .vertical).textFieldStyle(.roundedBorder).font(.db(12)).lineLimit(1...4)
                .accessibilityLabel("New property’s value")
            HStack {
                Spacer()
                Button("Cancel") { model.isAdding = false }.controlSize(.small)
                Button("Review SQL…") {
                    let name = model.newName.trimmingCharacters(in: .whitespaces)
                    present(model.review(name, to: model.newValue, title: "Add “\(name)” to “\(model.node.title)”"))
                }
                .controlSize(.small)
                .disabled(model.newName.trimmingCharacters(in: .whitespaces).isEmpty || model.newValue.isEmpty)
            }
        }
    }

    private func present(_ state: RelationalChangeState?) {
        state?.present(over: window?.window)
    }
}

// MARK: Statistics

/// A statistic's details as read: its facts, histogram and density vector.
@Observable
final class SQLServerStatisticModel {
    let name: String
    let object: RelationalObjectRef
    let connection: RelationalOpenConnection
    private(set) var details: SQLServerStatisticDetails?
    private(set) var problem: String?

    init(name: String, object: RelationalObjectRef, connection: RelationalOpenConnection) {
        self.name = name
        self.object = object
        self.connection = connection
    }

    func load() async {
        guard let session = connection.session else { return }
        do {
            details = try await SQLServerStatistics.details(of: name, on: object, session: session)
            problem = nil
        } catch is CancellationError {
            return
        } catch {
            if connection.noteFailure(error) { return }
            problem = OpenConnection.message(error)
        }
    }
}

private struct SQLServerStatisticSection: View {
    @State var model: SQLServerStatisticModel

    var body: some View {
        RelationalDetailsSection(title: "Statistics") {
            if let details = model.details {
                RelationalPropertyGrid(rows: facts(details.statistic))
                if details.histogram.isEmpty {
                    Text("Its histogram is empty: the statistic hasn’t been built from any rows yet.").font(.db(11.5)).foregroundStyle(Theme.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    histogram(details.histogram)
                }
                if let density = details.densityVector, !density.isEmpty {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Density").font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
                        RelationalPropertyGrid(rows: density.map { entry in
                            (entry.columns, entry.allDensity.map { Self.density($0) } ?? "Unknown")
                        })
                    }
                }
                if let note = details.note {
                    Label(note, systemImage: "info.circle").font(.db(11)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                }
            } else if let problem = model.problem {
                Text(problem).font(.db(11)).foregroundStyle(Theme.danger).fixedSize(horizontal: false, vertical: true)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .task { if model.details == nil { await model.load() } }
    }

    private func facts(_ statistic: SQLServerStatistic) -> [(String, String)] {
        var rows = [("Columns", statistic.columns.joined(separator: ", "))]
        let origins: [SQLServerStatistic.Origin: String] = [.index: "Its index", .automatic: "The server, for a query", .user: "CREATE STATISTICS"]
        rows.append(("Made by", origins[statistic.origin] ?? ""))
        rows.append(("Updated", statistic.lastUpdated ?? "Never"))
        if let rows2 = statistic.rows {
            var text = rows2.formatted() + " rows"
            if let sampled = statistic.rowsSampled, rows2 > 0 {
                text += sampled >= rows2 ? ", all read" : ", \(sampled.formatted()) read (\((Double(sampled) / Double(rows2)).formatted(.percent.precision(.fractionLength(0...1)))))"
            }
            rows.append(("Saw", text))
        }
        if let modifications = statistic.modifications { rows.append(("Changes since", modifications.formatted())) }
        if let steps = statistic.steps { rows.append(("Steps", steps.formatted())) }
        if let filter = statistic.filter { rows.append(("Filter", filter)) }
        var options: [String] = []
        if statistic.noRecompute { options.append("not updated by the server") }
        if statistic.isIncremental { options.append("per partition") }
        if statistic.autoDrop { options.append("dropped by the server when in the way") }
        if !options.isEmpty { rows.append(("Options", options.joined(separator: ", "))) }
        return rows
    }

    private static func density(_ value: Double) -> String {
        guard value > 0 else { return "0" }
        let distinct = 1 / value
        return value.formatted(.number.precision(.significantDigits(3))) + " (about \(Int(distinct.rounded()).formatted()) distinct)"
    }

    private func histogram(_ steps: [SQLServerHistogramStep]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Histogram").font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
            Chart {
                ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                    BarMark(x: .value("Step", index + 1), y: .value("Rows", step.rangeRows))
                        .foregroundStyle(by: .value("Rows", "Between bounds"))
                    BarMark(x: .value("Step", index + 1), y: .value("Rows", step.equalRows))
                        .foregroundStyle(by: .value("Rows", "At the bound"))
                }
            }
            .chartForegroundStyleScale(["At the bound": Theme.accent, "Between bounds": Theme.accent.opacity(0.4)])
            .chartXScale(domain: 0.5...(Double(steps.count) + 0.5))
            .chartLegend(position: .bottom, alignment: .leading)
            .chartXAxisLabel("Step", alignment: .trailing)
            .frame(height: 150)
            .accessibilityLabel("Histogram of \(model.name): \(steps.count) steps")
            DisclosureGroup("Steps") {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 3) {
                    GridRow {
                        Text("Up to").gridColumnAlignment(.leading)
                        Text("At it").gridColumnAlignment(.trailing)
                        Text("Before").gridColumnAlignment(.trailing)
                        Text("Distinct").gridColumnAlignment(.trailing)
                    }
                    .font(.db(10.5, .semibold))
                    .foregroundStyle(Theme.textSecondary)
                    ForEach(Array(steps.enumerated()), id: \.offset) { _, step in
                        GridRow {
                            Text(step.rangeHighKey ?? "NULL").lineLimit(1).truncationMode(.middle)
                            Text(step.equalRows.formatted(.number.precision(.fractionLength(0...1))))
                            Text(step.rangeRows.formatted(.number.precision(.fractionLength(0...1))))
                            Text(step.distinctRangeRows.formatted(.number.precision(.fractionLength(0...1))))
                        }
                        .font(.code(11))
                        .textSelection(.enabled)
                    }
                }
            }
            .font(.db(11.5))
        }
    }
}
