import AppKit
import PuggleDBKit
import SwiftUI

/// A definition tab: where the object is, the kind of script and its commands (Script Options, Copy, Open in Console,
/// Save As…, Refresh) in the header, then the script, colored and read-only, and what it is below.
struct RelationalDDLView: View {
    @Bindable var model: RelationalDDLModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: RelationalStructureDisplay(model.connection), database: model.target.database,
                                 item: (model.symbol, model.displayName), tool: model.kind.displayName) {
                optionsMenu
                BarButton(title: "Copy", symbol: "doc.on.doc", help: "Copy the script", isDisabled: model.text == nil) { model.copy() }
                BarButton(title: "Open in Console", symbol: "terminal", help: "Open the script in a new console, to change and run it",
                          isDisabled: model.text == nil) { model.openInConsole() }
                BarButton(title: "Save As…", symbol: "square.and.arrow.down", help: "Save the script to a file", isDisabled: model.text == nil) { model.saveAs() }
                BarDivider()
                BarButton(symbol: "arrow.clockwise", help: "Read the script again") { model.load() }
            }
            Divider()
            content
            Divider()
            RelationalStatusBar {
                if model.isLoading { ProgressView().controlSize(.small) }
                Text(model.kindName)
                Spacer()
                if model.text != nil { Text("\(model.lineCount) \(model.lineCount == 1 ? "line" : "lines")") }
            }
        }
        .background(Theme.surface)
        .onAppear { if model.text == nil, !model.isLoading { model.load() } }
    }

    /// What the script holds besides the definition, and the server it’s written for.
    private var optionsMenu: some View {
        Menu {
            Toggle("USE the Database First", isOn: $model.options.includeUse)
            Toggle("Check Whether Objects Exist", isOn: $model.options.checkExistence)
            Divider()
            Toggle("Descriptions and Other Extended Properties", isOn: $model.options.includeExtendedProperties)
            Toggle("Permissions", isOn: $model.options.includePermissions)
            Toggle("Owners", isOn: $model.options.includeOwner)
            Toggle("Collations", isOn: $model.options.includeCollation)
            Divider()
            Toggle("Indexes", isOn: $model.options.includeIndexes)
            Toggle("Triggers", isOn: $model.options.includeTriggers)
            Toggle("Statistics", isOn: $model.options.includeStatistics)
            let targets = RelationalStructureKind(model.connection)?.scriptTargets ?? []
            if !targets.isEmpty {
                Divider()
                Picker("Write For", selection: $model.options.targetVersion) {
                    ForEach(targets) { target in Text(target.title).tag(target.version) }
                }
            }
        } label: {
            Label("Script Options", systemImage: "slider.horizontal.3").font(.db(12))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Choose what the script holds besides the definition, and the server it’s written for")
    }

    @ViewBuilder private var content: some View {
        if let text = model.text, let dialect = model.connection.dialect {
            if let error = model.error {
                NoticeBar(text: error)
                Divider()
            }
            RelationalSQLText(text: text, syntax: dialect, accessibilityLabel: "The \(model.kind.displayName) script of \(model.target.name)")
        } else if let error = model.error {
            EmptyStateView(symbol: "exclamationmark.triangle", title: "The script couldn’t be written.", message: error, buttonTitle: "Try Again") {
                model.load()
            }
        } else {
            VStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("Writing the script…").font(.db(12)).foregroundStyle(Theme.textSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
