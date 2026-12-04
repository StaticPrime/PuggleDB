import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Command Helper panel's state (Workbench area): the search, the group the list is limited to, and the command it
/// shows, which follows the command at the caret in the Workbench editor and in the CLI while nothing is searched for.
/// One per window (`RedisDrawerModel.commandHelper`).
@Observable
final class RedisCommandHelperModel {
    /// The search field's text: names and summaries.
    var searchText = ""
    /// The group the list is limited to (`RedisCommandGroup.id`); nil for every group.
    var groupID: String?
    /// The command shown in full; nil shows the list.
    var shownCommand: String?
    /// The command last typed in the editor or the CLI.
    private(set) var followedCommand: String?
    /// Where Insert writes: the Workbench editor or the CLI's input line, whichever had the keyboard last.
    @ObservationIgnored weak var target: (any RedisCommandTarget)?

    /// Shows the command typed in the editor or the CLI, unless a search is under way.
    func follow(_ name: String) {
        guard name != followedCommand else { return }
        followedCommand = name
        guard searchText.isEmpty else { return }
        shownCommand = name
    }

    /// Back to the list.
    func showList() {
        shownCommand = nil
    }

    /// The commands the list shows for a catalog: those matching the search, in the group.
    func results(in catalog: RedisCommandCatalog) -> [RedisCommandDoc] {
        let group = groupID.flatMap { id in catalog.groups.first { $0.id == id } }
        return catalog.search(searchText, in: group)
    }

    /// Insert: the command's template (with its optional arguments as placeholders too, when asked) where the keyboard
    /// was last, in the editor or the CLI; with neither, in the Workbench in front, or else the CLI.
    @discardableResult
    func insert(_ doc: RedisCommandDoc, includingOptional: Bool = false, workspace: RedisWorkspaceModel?) -> Bool {
        let template = doc.template(includingOptional: includingOptional)
        if let target {
            target.insert(template)
            return true
        }
        if let editor = workspace?.selectedTab?.workbench?.editor {
            editor.insert(template)
            return true
        }
        if let workbench = workspace?.selectedTab?.workbench {
            workbench.insertCommand(template.text)
            return true
        }
        NSSound.beep()
        return false
    }

    /// A connection was disconnected: the helper forgets what it read from that server.
    func disconnected(_ connection: RedisOpenConnection) {
        if connection.workspace?.frontConnection == nil { shownCommand = nil }
    }

    /// The window is closing.
    func close() {
        target = nil
    }
}

/// The drawer's Command Helper panel (Workbench area): every command the server in front knows (from its own
/// `COMMAND DOCS`, so commands it lacks never show), searchable by name and summary and filtered by group, with how to
/// write each one: its syntax, its arguments marked required, optional or repeatable, the version that added it, its
/// complexity and whether it's deprecated, and Insert, which writes it where the keyboard was.
struct RedisCommandHelperPanel: View {
    let drawer: RedisDrawerModel
    let app: AppModel

    var body: some View {
        if let connection = drawer.connection, connection.session != nil {
            RedisCommandHelperContent(model: drawer.commandHelper, connection: connection, workspace: drawer.workspace)
                .task(id: connection.session.map { ObjectIdentifier($0) }) {
                    await RedisCommandKnowledge.shared.loadCatalog(for: connection)
                }
        } else {
            EmptyStateView(symbol: "book", title: "Command Helper",
                           message: drawer.connection.map { "“\($0.name)” isn’t connected. Once it is, every command it knows shows here." }
                               ?? "Connect to a Redis server to see how to write each of its commands.")
        }
    }
}

private struct RedisCommandHelperContent: View {
    @Bindable var model: RedisCommandHelperModel
    let connection: RedisOpenConnection
    weak var workspace: RedisWorkspaceModel?

    private var knowledge: RedisCommandKnowledge { .shared }

    var body: some View {
        VStack(spacing: 0) {
            searchBar
            Divider()
            if let catalog = knowledge.catalog(for: connection) {
                if model.searchText.isEmpty, let name = model.shownCommand, let doc = catalog.doc(named: name) {
                    RedisCommandDetail(doc: doc, catalog: catalog, model: model, workspace: workspace)
                } else {
                    list(catalog)
                }
            } else if let error = knowledge.catalogError(for: connection) {
                EmptyStateView(symbol: "exclamationmark.triangle", title: "Commands Unavailable",
                               message: "The server’s commands couldn’t be read. \(error)", buttonTitle: "Try Again") {
                    Task { await RedisCommandKnowledge.shared.loadCatalog(for: connection) }
                }
            } else {
                ProgressView("Reading the server’s commands…")
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var searchBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11))
                .foregroundStyle(Theme.textTertiary)
                .accessibilityHidden(true)
            TextField("Search commands", text: $model.searchText)
                .textFieldStyle(.plain)
                .font(.db(12))
                .accessibilityLabel("Search commands by name or summary")
            if !model.searchText.isEmpty {
                IconButton(symbol: "xmark.circle.fill", help: "Clear the search", size: 18, iconSize: 11) { model.searchText = "" }
            }
            Menu {
                Button("All Groups") { model.groupID = nil }
                if let catalog = knowledge.catalog(for: connection) {
                    Divider()
                    ForEach(catalog.groups) { group in
                        Button(group.displayName) {
                            model.groupID = group.id
                            model.shownCommand = nil
                        }
                    }
                }
            } label: {
                Image(systemName: model.groupID == nil ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                    .foregroundStyle(model.groupID == nil ? Theme.icon : Theme.accent)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(groupHelp)
            .accessibilityLabel(groupHelp)
        }
        .padding(.horizontal, 8)
        .frame(height: 30)
    }

    private var groupHelp: String {
        guard let id = model.groupID, let group = knowledge.catalog(for: connection)?.groups.first(where: { $0.id == id }) else {
            return "Show one group of commands"
        }
        return "Showing \(group.displayName) commands"
    }

    private func list(_ catalog: RedisCommandCatalog) -> some View {
        let results = model.results(in: catalog)
        return Group {
            if results.isEmpty {
                Text(model.searchText.isEmpty ? "No commands in this group." : "No command matches “\(model.searchText)”.")
                    .font(.db(12))
                    .foregroundStyle(Theme.textTertiary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(results) { doc in
                    Button {
                        model.searchText = ""
                        model.shownCommand = doc.name
                    } label: {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(doc.name)
                                .font(.code(11.5, .semibold))
                                .foregroundStyle(doc.isDeprecated ? Theme.textTertiary : Theme.textPrimary)
                                .strikethrough(doc.isDeprecated)
                            Text(doc.argumentSyntax.isEmpty ? doc.summary : doc.argumentSyntax)
                                .font(doc.argumentSyntax.isEmpty ? .db(11) : .code(10.5))
                                .foregroundStyle(Theme.textSecondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(doc.summary)
                    .accessibilityLabel(doc.name + ". " + doc.summary)
                }
                .listStyle(.plain)
            }
        }
    }
}

/// One command in full: its syntax, summary, arguments, history and Insert.
private struct RedisCommandDetail: View {
    let doc: RedisCommandDoc
    let catalog: RedisCommandCatalog
    let model: RedisCommandHelperModel
    weak var workspace: RedisWorkspaceModel?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Button {
                    model.showList()
                } label: {
                    Label("All Commands", systemImage: "chevron.left")
                        .font(.db(11.5))
                }
                .buttonStyle(.borderless)
                .help("Back to the list of commands")
                Spacer()
                Button("Insert") { model.insert(doc, workspace: workspace) }
                    .controlSize(.small)
                    .help("Write \(doc.name) where you were typing, in the Workbench or the CLI")
                Menu {
                    Button("Insert with Optional Arguments") { model.insert(doc, includingOptional: true, workspace: workspace) }
                } label: {
                    EmptyView()
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .controlSize(.small)
                .accessibilityLabel("More ways to insert")
            }
            .padding(.horizontal, 8)
            .frame(height: 28)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(doc.name).font(.code(14, .bold)).foregroundStyle(Theme.textPrimary).textSelection(.enabled)
                        Text(doc.group.displayName)
                            .font(.db(10, .semibold))
                            .foregroundStyle(Theme.onSelection)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Theme.selection))
                    }
                    Text(doc.syntax)
                        .font(.code(11.5))
                        .foregroundStyle(Theme.textPrimary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.hover))
                    if !doc.summary.isEmpty {
                        Text(doc.summary).font(.db(12)).foregroundStyle(Theme.textPrimary).fixedSize(horizontal: false, vertical: true)
                    }
                    if doc.isDeprecated {
                        Label(deprecation, systemImage: "exclamationmark.triangle.fill")
                            .font(.db(11.5))
                            .foregroundStyle(Theme.warning)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !doc.arguments.isEmpty {
                        section("Arguments")
                        ForEach(Array(doc.arguments.enumerated()), id: \.offset) { _, argument in
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                badge(for: argument)
                                Text(argument.syntax)
                                    .font(.code(11))
                                    .foregroundStyle(Theme.textPrimary)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .help(argument.summary ?? "")
                        }
                    } else if !doc.hasArguments, doc.subcommands.isEmpty {
                        Text("The server doesn’t describe this command’s arguments.")
                            .font(.db(11.5)).foregroundStyle(Theme.textTertiary)
                    }
                    if !doc.subcommands.isEmpty {
                        section("Subcommands")
                        ForEach(doc.subcommands, id: \.self) { name in
                            Button(name) { model.shownCommand = name }
                                .buttonStyle(.link)
                                .font(.code(11.5))
                        }
                    }
                    facts
                    if !doc.history.isEmpty {
                        section("History")
                        ForEach(Array(doc.history.enumerated()), id: \.offset) { _, change in
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(change.version).font(.code(11, .semibold)).foregroundStyle(Theme.textSecondary)
                                Text(change.text).font(.db(11.5)).foregroundStyle(Theme.textPrimary).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var facts: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let since = doc.since, !since.isEmpty {
                fact("Since", "Redis " + since)
            }
            if let complexity = doc.complexity, !complexity.isEmpty {
                fact("Complexity", complexity)
            }
            if let module = doc.module, !module.isEmpty {
                fact("Module", module)
            }
        }
    }

    private var deprecation: String {
        var text = "Deprecated" + (doc.deprecatedSince.map { " since Redis " + $0 } ?? "") + "."
        if let replacement = doc.replacedBy?.replacingOccurrences(of: "`", with: ""), !replacement.isEmpty {
            text += " Use " + replacement + " instead."
        }
        return text
    }

    private func section(_ title: String) -> some View {
        Text(title).font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary).padding(.top, 2)
    }

    private func fact(_ name: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(name + ":").font(.db(11.5, .semibold)).foregroundStyle(Theme.textSecondary)
            Text(value).font(.db(11.5)).foregroundStyle(Theme.textPrimary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func badge(for argument: RedisCommandArgument) -> some View {
        let (title, color): (String, Color) = argument.isMultiple ? ("Multiple", Theme.groupAny)
            : argument.isOptional ? ("Optional", Theme.textTertiary) : ("Required", Theme.accentText)
        return Text(title)
            .font(.db(9.5, .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .overlay(Capsule().strokeBorder(color.opacity(0.6), lineWidth: 1))
            .frame(width: 62, alignment: .leading)
    }
}
