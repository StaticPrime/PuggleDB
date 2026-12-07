import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// Stage Properties and File Format Properties: a named stage's (or file format's) facts from SHOW and every property
/// DESCRIBE gives, grouped as DESCRIBE groups them (a stage's file format, copy options, location, credentials, directory
/// table), those away from their defaults marked. Read with SHOW and DESCRIBE, so it never wakes a warehouse.
@Observable
final class SnowflakeStagePropertiesModel: RelationalTabModel {
    /// What it shows.
    enum Subject: Hashable {
        case stage(RelationalObjectRef)
        case fileFormat(RelationalObjectRef)

        var ref: RelationalObjectRef {
            switch self {
            case .stage(let ref), .fileFormat(let ref): ref
            }
        }

        var isStage: Bool { if case .stage = self { true } else { false } }
    }

    let connection: RelationalOpenConnection
    let subject: Subject
    @ObservationIgnored weak var hostWindow: NSWindow?
    /// SHOW's row; nil until read (or when SHOW doesn't list it).
    private(set) var stageInfo: SnowflakeStageInfo?
    private(set) var formatInfo: SnowflakeFileFormatInfo?
    /// DESCRIBE's properties; nil until read.
    private(set) var properties: [SnowflakeStageProperty]?
    private(set) var isLoading = false
    private(set) var problem: String?
    /// Only the properties away from their defaults are shown.
    var changedOnly = false
    @ObservationIgnored private var task: Task<Void, Never>?

    init(connection: RelationalOpenConnection, subject: Subject) {
        self.connection = connection
        self.subject = subject
    }

    /// "snowflake.stage-properties:SHOP.PUBLIC.RAW".
    static func identity(of subject: Subject) -> String {
        (subject.isStage ? "snowflake.stage-properties:" : "snowflake.format-properties:") + SnowflakeDialect().qualifiedName(subject.ref)
    }

    var tabArea: RelationalTabArea { .tool }
    var tabTitle: String { subject.ref.name }
    var tabSymbol: String { subject.isStage ? "info.circle" : "doc.text" }
    var tabIdentity: String? { Self.identity(of: subject) }

    func makeView(app: AppModel) -> AnyView { AnyView(SnowflakeStagePropertiesView(model: self)) }

    func refresh() { load() }

    func close() { task?.cancel() }

    func load() {
        task?.cancel()
        task = Task { await read() }
    }

    /// Reads SHOW's row and DESCRIBE's properties; whether it did.
    @discardableResult
    func read() async -> Bool {
        guard let session = connection.snowflakeSession else {
            problem = SnowflakeStageText.notConnected(connection)
            return false
        }
        isLoading = true
        defer { isLoading = false }
        do {
            switch subject {
            case .stage(let ref):
                let described = try await SnowflakeStages.describe(ref, session: session)
                stageInfo = try await SnowflakeStages.info(ref, session: session)
                properties = described
            case .fileFormat(let ref):
                let described = try await SnowflakeFileFormats.describe(ref, session: session)
                formatInfo = try await SnowflakeFileFormats.info(ref, session: session)
                properties = described
            }
            try Task.checkCancellation()
            problem = nil
            return true
        } catch is CancellationError {
            return false
        } catch {
            if connection.noteFailure(error) { return false }
            problem = SnowflakeStageText.message(error)
            return false
        }
    }

    /// A group of DESCRIBE's properties.
    struct Group: Identifiable {
        let title: String
        let properties: [SnowflakeStageProperty]

        var id: String { title }
    }

    /// The properties shown, in DESCRIBE's groups and order.
    var groups: [Group] {
        var order: [String] = []
        var byGroup: [String: [SnowflakeStageProperty]] = [:]
        for property in properties ?? [] where !changedOnly || !property.isDefault {
            if byGroup[property.group] == nil { order.append(property.group) }
            byGroup[property.group, default: []].append(property)
        }
        return order.map { Group(title: SnowflakeStageProperty.groupTitle($0), properties: byGroup[$0] ?? []) }
    }

    /// How many properties are away from their defaults.
    var changedCount: Int { (properties ?? []).filter { !$0.isDefault }.count }

    /// The Snowflake window the tab is in.
    var windowController: SnowflakeWindowController? { hostWindow?.windowController as? SnowflakeWindowController }
}

struct SnowflakeStagePropertiesView: View {
    @Bindable var model: SnowflakeStagePropertiesModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: RelationalStructureDisplay(model.connection), database: model.subject.ref.database,
                                 item: (symbol: model.subject.isStage ? "tray.full" : "doc.text", name: SnowflakeDialect().qualifiedName(model.subject.ref)),
                                 tool: model.subject.isStage ? "Stage Properties" : "File Format Properties") {
                BarButton(symbol: "arrow.clockwise", help: "Read the properties again (⌘R)") { model.refresh() }
            }
            Divider()
            if let problem = model.problem {
                SnowflakeStageNote(text: problem)
                Divider()
            }
            content
        }
        .background(Theme.surface)
        .task { if model.properties == nil { await model.read() } }
    }

    @ViewBuilder
    private var content: some View {
        if model.properties == nil {
            Group {
                if model.isLoading || model.problem == nil {
                    ProgressView("Reading the properties…").controlSize(.small)
                } else {
                    EmptyStateView(symbol: "info.circle", title: "Couldn’t Read the Properties", message: "Fix what the note says, then refresh.")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.canvas)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    facts
                    HStack {
                        Toggle("Only those changed from their defaults", isOn: $model.changedOnly).toggleStyle(.checkbox)
                        Spacer()
                        Text(model.changedCount == 1 ? "1 property differs from its default" : "\(model.changedCount) properties differ from their defaults")
                            .font(.db(11)).foregroundStyle(Theme.textTertiary)
                    }
                    ForEach(model.groups) { group in
                        SnowflakeStageSection(title: group.title) {
                            ForEach(group.properties) { property in row(property) }
                        }
                    }
                }
                .padding(16)
                .frame(maxWidth: 900, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(Theme.canvas)
            .contextMenu { menu }
        }
    }

    @ViewBuilder
    private var facts: some View {
        SnowflakeStageSection(title: model.subject.isStage ? "Stage" : "File format") {
            if let info = model.stageInfo {
                SnowflakeStageFact(label: "Kind", value: info.kindName)
                if info.isExternal {
                    SnowflakeStageFact(label: "URL", value: info.url, isCode: true)
                    SnowflakeStageFact(label: "Storage integration", value: info.storageIntegration, isCode: true)
                    SnowflakeStageFact(label: "Credentials", value: info.hasCredentials ? "Kept by the stage" : "None")
                    SnowflakeStageFact(label: "Where", value: [info.cloud, info.region].filter { !$0.isEmpty }.joined(separator: " · "))
                }
                SnowflakeStageFact(label: "Directory table", value: info.hasDirectoryTable ? "Yes" : "No")
                SnowflakeStageFact(label: "Owner", value: info.owner)
                SnowflakeStageFact(label: "Created", value: info.createdOn)
                SnowflakeStageFact(label: "Comment", value: info.comment)
            } else if let info = model.formatInfo {
                SnowflakeStageFact(label: "Type", value: info.typeName, isCode: true)
                SnowflakeStageFact(label: "Owner", value: info.owner)
                SnowflakeStageFact(label: "Created", value: info.createdOn)
                SnowflakeStageFact(label: "Comment", value: info.comment)
            } else {
                SnowflakeStageFact(label: "Name", value: model.subject.ref.name, isCode: true)
            }
        }
    }

    private func row(_ property: SnowflakeStageProperty) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(property.name)
                .font(.code(12, property.isDefault ? .regular : .semibold))
                .foregroundStyle(property.isDefault ? Theme.textSecondary : Theme.accentText)
                .frame(width: 260, alignment: .trailing)
                .help(property.type)
            Text(property.value.isEmpty ? "—" : property.value)
                .font(.code(12))
                .foregroundStyle(property.value.isEmpty ? Theme.textTertiary : Theme.textPrimary)
                .textSelection(.enabled)
                .lineLimit(3)
            if !property.isDefault {
                Text("default " + (property.defaultValue.isEmpty ? "—" : property.defaultValue))
                    .font(.db(11))
                    .foregroundStyle(Theme.textTertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var menu: some View {
        switch model.subject {
        case .stage(let ref):
            Button("Browse Stage") { model.windowController?.openSnowflakeStageBrowser(.named(ref), info: model.stageInfo, on: model.connection) }
            Button("Edit Stage…") { SnowflakeStageSheets.editStage(ref, on: model.connection, over: model.hostWindow) }
                .disabled(!RelationalWindowController.isWritable(model.connection))
        case .fileFormat(let ref):
            Button("Edit File Format…") { SnowflakeFormatSheets.editFormat(ref, on: model.connection, over: model.hostWindow) }
                .disabled(!RelationalWindowController.isWritable(model.connection))
        }
        Divider()
        Button("Refresh") { model.refresh() }
    }
}
