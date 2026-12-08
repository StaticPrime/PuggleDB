import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// Create Table…'s form: the table's name and keys, its capacity mode and capacity, global and local secondary indexes,
/// the stream, the encryption key, the table class, deletion protection, tags and a resource-based policy. It says why
/// DynamoDB would refuse the table as the form changes (`DynamoDBTableDefinition.problems`), shows the CreateTable
/// request, and sends it; DynamoDB's refusal stays in the sheet. Once DynamoDB takes it, `created` opens the table's
/// settings tab, which waits for it to be ACTIVE.
@Observable
final class DynamoDBCreateTableState {
    /// A global secondary index in the form.
    struct GlobalIndexRow: Identifiable, Equatable {
        let id = UUID()
        var name = ""
        var partitionName = ""
        var partitionType: DynamoDBValueType = .string
        var hasSortKey = false
        var sortName = ""
        var sortType: DynamoDBValueType = .string
        var projection: DynamoDBProjection.ProjectionType = .all
        var included = ""
        var read = 5
        var write = 5
    }

    /// A local secondary index in the form.
    struct LocalIndexRow: Identifiable, Equatable {
        let id = UUID()
        var name = ""
        var sortName = ""
        var sortType: DynamoDBValueType = .string
        var projection: DynamoDBProjection.ProjectionType = .all
        var included = ""
    }

    /// The sheet showing now, for the self-test.
    static weak var shown: DynamoDBCreateTableState?

    let connection: DynamoDBOpenConnection

    var tableName = ""
    var partitionName = ""
    var partitionType: DynamoDBValueType = .string
    var hasSortKey = false
    var sortName = ""
    var sortType: DynamoDBValueType = .string
    var billingMode: DynamoDBBillingMode = .onDemand
    var readUnits = 5
    var writeUnits = 5
    var maximumRead: Int?
    var maximumWrite: Int?
    var globalIndexes: [GlobalIndexRow] = []
    var localIndexes: [LocalIndexRow] = []
    var streamType: DynamoDBStreamViewType?
    let keyPicker: DynamoDBKeyPickerState
    var tableClass: DynamoDBTableClass = .standard
    var deletionProtection = false
    var tagRows: [DynamoDBTableChangeState.TagRow] = []
    var hasPolicy = false
    var policyText = ""

    private(set) var isSending = false
    private(set) var refusal: String?
    @ObservationIgnored var close: () -> Void = {}
    /// Called with the table DynamoDB is making, once it has taken the request.
    @ObservationIgnored var created: (DynamoDBTableDescription) -> Void = { _ in }

    init(connection: DynamoDBOpenConnection) {
        self.connection = connection
        keyPicker = DynamoDBKeyPickerState(canList: DynamoDBTablesArea.hasSideServices(connection))
    }

    /// Whether the connection has tags and policies (not DynamoDB local).
    var hasSideServices: Bool { DynamoDBTablesArea.hasSideServices(connection) }

    private static func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespaces) }

    private static func names(_ text: String) -> [String] {
        text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// The table the form describes.
    var definition: DynamoDBTableDefinition {
        var definition = DynamoDBTableDefinition(
            tableName: Self.trimmed(tableName),
            partitionKey: DynamoDBAttributeDefinition(attributeName: Self.trimmed(partitionName), attributeType: partitionType),
            sortKey: hasSortKey ? DynamoDBAttributeDefinition(attributeName: Self.trimmed(sortName), attributeType: sortType) : nil,
            billingMode: billingMode)
        if billingMode == .provisioned {
            definition.capacity = DynamoDBCapacityUnits(read: readUnits, write: writeUnits)
        } else if maximumRead != nil || maximumWrite != nil {
            definition.onDemandMaximum = DynamoDBOnDemandMaximum(read: maximumRead, write: maximumWrite)
        }
        definition.globalIndexes = globalIndexes.map { row in
            DynamoDBGlobalIndexDefinition(
                name: Self.trimmed(row.name),
                partitionKey: DynamoDBAttributeDefinition(attributeName: Self.trimmed(row.partitionName), attributeType: row.partitionType),
                sortKey: row.hasSortKey ? DynamoDBAttributeDefinition(attributeName: Self.trimmed(row.sortName), attributeType: row.sortType) : nil,
                projection: DynamoDBProjection(projectionType: row.projection, nonKeyAttributes: row.projection == .include ? Self.names(row.included) : []),
                capacity: billingMode == .provisioned ? DynamoDBCapacityUnits(read: row.read, write: row.write) : nil)
        }
        definition.localIndexes = localIndexes.map { row in
            DynamoDBLocalIndexDefinition(
                name: Self.trimmed(row.name),
                sortKey: DynamoDBAttributeDefinition(attributeName: Self.trimmed(row.sortName), attributeType: row.sortType),
                projection: DynamoDBProjection(projectionType: row.projection, nonKeyAttributes: row.projection == .include ? Self.names(row.included) : []))
        }
        definition.stream = streamType
        definition.encryption = keyPicker.key
        definition.tableClass = tableClass
        definition.deletionProtection = deletionProtection
        if hasSideServices {
            definition.tags = tagRows.filter { !($0.key.isEmpty && $0.value.isEmpty) }.map { DynamoDBTag(key: Self.trimmed($0.key), value: $0.value) }
            if hasPolicy { definition.resourcePolicy = DynamoDBNaming.minified(policy: policyText) ?? policyText }
        }
        return definition
    }

    /// Why DynamoDB would refuse the table as the form has it; empty when it looks right.
    var problems: [String] {
        if connection.isReadOnly { return [DynamoDBTablesArea.readOnlySentence] }
        var problems = definition.problems
        if let tables = connection.tables, tables.contains(Self.trimmed(tableName)) {
            problems.insert("The account already has a table named “\(Self.trimmed(tableName))” in this region.", at: 0)
        }
        return problems
    }

    var requestText: String { DynamoDBRequestText.text(of: DynamoDBCreateTableRequest(definition)) }

    var canSend: Bool { problems.isEmpty && !isSending }

    /// Sends CreateTable; closes once DynamoDB has taken it.
    func go() async {
        guard canSend else { return }
        guard let session = connection.session else {
            refusal = "The connection isn’t connected."
            return
        }
        isSending = true
        refusal = nil
        do {
            let table = try await session.client.send(DynamoDBCreateTableRequest(definition))
            isSending = false
            close()
            created(table)
        } catch {
            isSending = false
            connection.noteFailure(error)
            refusal = DynamoDBOpenConnection.message(error)
        }
    }

    /// Starts the policy from a template the first time it's added.
    func addPolicy() {
        hasPolicy = true
        if policyText.isEmpty {
            policyText = DynamoDBTableChangeState.policyTemplate(DynamoDBTableDescription(tableName: Self.trimmed(tableName).isEmpty ? "<table>" : Self.trimmed(tableName)))
        }
    }
}

/// Shows Create Table… over a window.
enum DynamoDBCreateTableSheet {
    static func present(_ state: DynamoDBCreateTableState, over window: NSWindow?) {
        RelationalSheet.present("Create Table", over: window, resizable: true) { closer in
            state.close = { [weak state] in
                closer.close()
                if let state, DynamoDBCreateTableState.shown === state { DynamoDBCreateTableState.shown = nil }
            }
            DynamoDBCreateTableState.shown = state
            return DynamoDBCreateTableView(state: state)
        }
    }
}

/// Create Table…'s content.
struct DynamoDBCreateTableView: View {
    @Bindable var state: DynamoDBCreateTableState

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "tablecells.badge.ellipsis").foregroundStyle(Theme.accent).accessibilityHidden(true)
                Text("Create a table in " + state.connection.place).font(.db(15, .bold))
            }
            .padding([.horizontal, .top], 18)
            .padding(.bottom, 10)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    keys
                    capacity
                    indexes
                    options
                    if state.hasSideServices { tagsAndPolicy }
                    DisclosureGroup("Request") {
                        Text(state.requestText).font(.code(11)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(6)
                            .background(RoundedRectangle(cornerRadius: 6).fill(Theme.field))
                    }
                    .font(.db(12))
                }
                .padding(.horizontal, 18)
                .padding(.bottom, 12)
            }
            .frame(minHeight: 300, idealHeight: 560)
            VStack(alignment: .leading, spacing: 6) {
                if let problem = state.problems.first {
                    Label {
                        Text(problem).font(.db(12)).fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "exclamationmark.circle").foregroundStyle(Theme.warning)
                    }
                    .accessibilityIdentifier("dynamoDBCreateTableProblem")
                }
                if let refusal = state.refusal {
                    Label {
                        Text(refusal).font(.db(12)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "xmark.octagon.fill").foregroundStyle(Theme.danger)
                    }
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 6)
            Divider()
            HStack(spacing: 8) {
                Button("Copy Request") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(state.requestText, forType: .string)
                }
                .help("Copy the CreateTable request PuggleDB sends")
                Spacer()
                if state.isSending {
                    ProgressView().controlSize(.small)
                    Text("Asking DynamoDB…").font(.db(12)).foregroundStyle(Theme.textSecondary)
                }
                Button("Cancel") { state.close() }.keyboardShortcut(.cancelAction)
                Button("Create Table") { Task { await state.go() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!state.canSend)
            }
            .padding(14)
        }
        .frame(minWidth: 700, idealWidth: 720)
    }

    private func heading(_ text: String) -> some View {
        Text(text).font(.db(13, .bold))
    }

    private func hint(_ text: String) -> some View {
        Text(text).font(.db(11)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Sections

    private var keys: some View {
        VStack(alignment: .leading, spacing: 8) {
            heading("Table")
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 8) {
                GridRow {
                    Text("Name:").gridColumnAlignment(.trailing)
                    TextField("orders", text: $state.tableName).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 300)
                        .accessibilityLabel("Table name")
                }
                GridRow {
                    Text("Partition key:")
                    DynamoDBKeyAttributeField(name: $state.partitionName, type: $state.partitionType, label: "Partition key")
                }
                GridRow {
                    Toggle("Sort key:", isOn: $state.hasSortKey).toggleStyle(.checkbox)
                    DynamoDBKeyAttributeField(name: $state.sortName, type: $state.sortType, label: "Sort key").disabled(!state.hasSortKey)
                }
            }
            .font(.db(12))
            hint("The keys can’t be changed once the table is made. Items with the same partition key are kept together, in sort key order.")
        }
    }

    private var capacity: some View {
        VStack(alignment: .leading, spacing: 8) {
            heading("Capacity")
            Picker("Capacity mode", selection: $state.billingMode) {
                Text("On-demand: pay per request").tag(DynamoDBBillingMode.onDemand)
                Text("Provisioned: read and write capacity units").tag(DynamoDBBillingMode.provisioned)
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 6) {
                if state.billingMode == .provisioned {
                    GridRow {
                        Text("Reads a second:").gridColumnAlignment(.trailing)
                        DynamoDBNumberField(value: $state.readUnits, label: "Read capacity units")
                    }
                    GridRow {
                        Text("Writes a second:")
                        DynamoDBNumberField(value: $state.writeUnits, label: "Write capacity units")
                    }
                } else {
                    GridRow {
                        Text("Most reads a second:").gridColumnAlignment(.trailing)
                        DynamoDBOptionalNumberField(value: $state.maximumRead, placeholder: "No maximum", label: "Most read request units a second")
                    }
                    GridRow {
                        Text("Most writes a second:")
                        DynamoDBOptionalNumberField(value: $state.maximumWrite, placeholder: "No maximum", label: "Most write request units a second")
                    }
                }
            }
            .font(.db(12))
            if state.connection.profile.deployment == .local { hint("DynamoDB local accepts capacity and ignores it.") }
        }
    }

    private var indexes: some View {
        VStack(alignment: .leading, spacing: 8) {
            heading("Indexes")
            ForEach($state.globalIndexes) { $row in
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text("Global").font(.db(11, .semibold)).foregroundStyle(Theme.accentText).frame(width: 46, alignment: .leading)
                        TextField("Index name", text: $row.name).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 180)
                            .accessibilityLabel("Global index name")
                        Spacer()
                        Button { state.globalIndexes.removeAll { $0.id == row.id } } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless).help("Remove the index").accessibilityLabel("Remove the index")
                    }
                    HStack(spacing: 6) {
                        Text("Partition").frame(width: 60, alignment: .trailing)
                        DynamoDBKeyAttributeField(name: $row.partitionName, type: $row.partitionType, label: "Index partition key")
                    }
                    HStack(spacing: 6) {
                        Toggle("Sort", isOn: $row.hasSortKey).toggleStyle(.checkbox).frame(width: 60, alignment: .trailing)
                        DynamoDBKeyAttributeField(name: $row.sortName, type: $row.sortType, label: "Index sort key").disabled(!row.hasSortKey)
                    }
                    HStack(spacing: 6) {
                        Text("Holds").frame(width: 60, alignment: .trailing)
                        DynamoDBTableProjectionField(projection: $row.projection, included: $row.included)
                        if state.billingMode == .provisioned {
                            DynamoDBNumberField(value: $row.read, label: "Index read capacity units")
                            Text("reads,").foregroundStyle(Theme.textSecondary)
                            DynamoDBNumberField(value: $row.write, label: "Index write capacity units")
                            Text("writes").foregroundStyle(Theme.textSecondary)
                        }
                    }
                }
                .font(.db(12))
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 6).fill(Theme.bar))
            }
            ForEach($state.localIndexes) { $row in
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text("Local").font(.db(11, .semibold)).foregroundStyle(Theme.accentText).frame(width: 46, alignment: .leading)
                        TextField("Index name", text: $row.name).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 180)
                            .accessibilityLabel("Local index name")
                        Spacer()
                        Button { state.localIndexes.removeAll { $0.id == row.id } } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless).help("Remove the index").accessibilityLabel("Remove the index")
                    }
                    HStack(spacing: 6) {
                        Text("Sort").frame(width: 60, alignment: .trailing)
                        DynamoDBKeyAttributeField(name: $row.sortName, type: $row.sortType, label: "Local index sort key")
                    }
                    HStack(spacing: 6) {
                        Text("Holds").frame(width: 60, alignment: .trailing)
                        DynamoDBTableProjectionField(projection: $row.projection, included: $row.included)
                    }
                }
                .font(.db(12))
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 6).fill(Theme.bar))
            }
            HStack {
                Button("Add Global Index") { state.globalIndexes.append(.init()) }
                Button("Add Local Index") { state.localIndexes.append(.init()) }
                    .disabled(state.localIndexes.count >= 5)
                    .help("A local index has the table’s partition key and another sort key; it can only be made with the table")
            }
            hint("Global indexes can be added later too; local ones only now, on a table with a sort key (at most 5).")
        }
    }

    private var options: some View {
        VStack(alignment: .leading, spacing: 10) {
            heading("Stream")
            Picker("Stream", selection: $state.streamType) {
                Text("Off").tag(DynamoDBStreamViewType?.none)
                ForEach(DynamoDBStreamViewType.allCases, id: \.self) { type in
                    Text(type.displayName).tag(DynamoDBStreamViewType?.some(type))
                }
            }
            .labelsHidden()
            .frame(width: 220)
            heading("Encryption")
            DynamoDBKeyPicker(state: state.keyPicker, connection: state.connection)
            heading("Table class")
            Picker("Table class", selection: $state.tableClass) {
                Text("Standard").tag(DynamoDBTableClass.standard)
                Text("Standard-IA: cheaper storage, dearer reads and writes").tag(DynamoDBTableClass.standardInfrequentAccess)
            }
            .labelsHidden()
            .frame(width: 360)
            Toggle("Deletion protection: DynamoDB won’t delete the table until it’s turned off", isOn: $state.deletionProtection)
                .toggleStyle(.checkbox)
        }
        .font(.db(12))
    }

    private var tagsAndPolicy: some View {
        VStack(alignment: .leading, spacing: 8) {
            heading("Tags")
            ForEach($state.tagRows) { $row in
                HStack(spacing: 6) {
                    TextField("Key", text: $row.key).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 200).accessibilityLabel("Tag key")
                    TextField("Value", text: $row.value).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 260).accessibilityLabel("Tag value")
                    Button { state.tagRows.removeAll { $0.id == row.id } } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless).help("Remove the tag").accessibilityLabel("Remove the tag")
                }
            }
            Button("Add Tag") { state.tagRows.append(.init(key: "", value: "")) }
                .disabled(state.tagRows.count >= DynamoDBNaming.maxTags)
            heading("Resource-based policy")
            if state.hasPolicy {
                TextEditor(text: $state.policyText)
                    .font(.code(11.5))
                    .frame(height: 180)
                    .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Theme.fieldBorder))
                    .accessibilityLabel("Policy")
                Button("No Policy") { state.hasPolicy = false }
            } else {
                Button("Add Policy…") { state.addPolicy() }
                hint("Without one, only IAM policies decide who may use the table.")
            }
        }
        .font(.db(12))
    }
}
