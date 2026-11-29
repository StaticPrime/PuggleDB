import AppKit
import PuggleDBKit
import SwiftUI

/// The visual query builder docked in a Workbench (⌘B, `RedisWorkbenchModel.queryBuilderPanel`): each Workbench has a
/// builder of its own, on an index chosen in the builder's header (a Workbench isn't tied to one). Read Editor reads
/// the search at the caret into the builder, Use in Editor puts the command back in its place (or on a line of its
/// own), and Run runs the built command as a card of the Workbench's. On a server without search, or a Workbench on
/// another database than 0, the panel says why there's nothing to build on.
@MainActor
enum RedisSearchBuilderHost {
    /// The panel for a Workbench.
    static let panel: (RedisWorkbenchModel) -> AnyView = { workbench in
        AnyView(RedisSearchHostedBuilder(workbench: workbench))
    }

    /// One Workbench's builder, kept while the Workbench is open.
    private struct Hosted {
        weak var workbench: RedisWorkbenchModel?
        let model: RedisSearchBuilderModel
    }

    private static var hosted: [ObjectIdentifier: Hosted] = [:]

    /// The builder of a Workbench, made the first time it's asked for.
    static func model(for workbench: RedisWorkbenchModel) -> RedisSearchBuilderModel {
        hosted = hosted.filter { $0.value.workbench != nil }
        if let existing = hosted[ObjectIdentifier(workbench)], existing.model.connection === workbench.connection {
            return existing.model
        }
        let model = RedisSearchBuilderModel.hosted(on: workbench.connection, useInEditor: { [weak workbench] line in
            if let workbench { useInEditor(line, in: workbench) }
        }, run: { [weak workbench] built in
            workbench?.start([RedisScriptCommand(built.command)], text: built.formattedLines().joined(separator: " "), parameters: nil, fromEditor: false)
        }, close: { [weak workbench] in
            workbench?.showsQueryBuilder = false
        }, readEditor: { [weak workbench] in
            workbench?.commandsToRun.first { ["FT.SEARCH", "FT.AGGREGATE"].contains($0.name) }?.text
        })
        hosted[ObjectIdentifier(workbench)] = Hosted(workbench: workbench, model: model)
        return model
    }

    /// Use in Editor: the command takes the place of the FT.SEARCH or FT.AGGREGATE on the caret's line (the one Read
    /// Editor reads), else goes on a line of its own after the caret's (or over the selection), as one change Undo
    /// takes back.
    static func useInEditor(_ line: String, in workbench: RedisWorkbenchModel) {
        guard let editor = workbench.editor else {
            workbench.insertCommand(line)
            return
        }
        let text = editor.string as NSString
        let selection = editor.selectedRange()
        guard selection.length == 0 else {
            workbench.insertCommand(line)
            return
        }
        let script = RedisScript(editor.string)
        if let command = script.command(atOffset: selection.location), command.lines.contains(script.line(atOffset: selection.location)),
           ["FT.SEARCH", "FT.AGGREGATE"].contains(command.name) {
            editor.setSelectedRange(command.range)
            workbench.insertCommand(line)
            return
        }
        let lineRange = text.lineRange(for: NSRange(location: min(selection.location, text.length), length: 0))
        guard !text.substring(with: lineRange).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            workbench.insertCommand(line)
            return
        }
        var end = NSMaxRange(lineRange)
        if end > lineRange.location, text.character(at: end - 1) == 0x0A { end -= 1 }
        editor.setSelectedRange(NSRange(location: end, length: 0))
        workbench.insertCommand("\n" + line)
    }
}

/// A Workbench's builder, or why it has nothing to build on.
private struct RedisSearchHostedBuilder: View {
    let workbench: RedisWorkbenchModel

    var body: some View {
        if !workbench.connection.capabilities.search {
            unavailable(title: "Search Isn’t Available",
                        message: "This server doesn’t include search, so there’s no index to build a search on. Redis 8 has search built in; older servers need the search module loaded.")
        } else if workbench.database != RedisIndexes.database {
            unavailable(title: "Search Indexes Live in Database 0",
                        message: "Redis keeps search indexes in database 0, and they read only its keys. This Workbench is on db\(workbench.database); switch it to database 0 to build a search.")
        } else {
            let model = RedisSearchBuilderHost.model(for: workbench)
            RedisSearchBuilderPanel(model: model)
                .onAppear { model.loadIndexNames() }
        }
    }

    private func unavailable(title: String, message: String) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text("Visual Query Builder").font(.db(13, .semibold)).foregroundStyle(Theme.textPrimary)
                Spacer()
                IconButton(symbol: "xmark", help: "Hide the Visual Query Builder (⌘B)", size: 22, iconSize: 10) { workbench.showsQueryBuilder = false }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            Divider()
            EmptyStateView(symbol: "text.magnifyingglass", title: title, message: message)
        }
        .background(Theme.surface)
    }
}
