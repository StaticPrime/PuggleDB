import AppKit
import PuggleDBKit
import SwiftUI

/// A result card: its header (open or close it, whether it worked, the command, the views it can show, where and when it
/// ran and how long the round trip took, and Copy, Run Again, Full Screen and Delete) over the result in the view chosen.
struct RedisWorkbenchCardView: View {
    let card: RedisWorkbenchCard
    let model: RedisWorkbenchModel

    var body: some View {
        VStack(spacing: 0) {
            RedisWorkbenchCardHeader(card: card, model: model, isFullScreen: false)
            if card.isExpanded {
                Divider()
                if card.isTooLargeToStore {
                    Label("This result is larger than the 1 MB the history keeps, so it won’t come back when the Workbench opens again.",
                          systemImage: "info.circle")
                        .font(.db(11))
                        .foregroundStyle(Theme.textSecondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Theme.bar)
                }
                RedisWorkbenchCardBody(card: card, model: model, fillsHeight: false)
            }
        }
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.surface))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Theme.divider, lineWidth: 1))
        .contextMenu { RedisWorkbenchCardMenu(card: card, model: model) }
    }
}

/// The card's commands, for its context menu.
private struct RedisWorkbenchCardMenu: View {
    let card: RedisWorkbenchCard
    let model: RedisWorkbenchModel

    var body: some View {
        Button("Copy Result") { RedisWorkbenchCardActions.copy(card.copyText) }
        Button("Copy Command") { RedisWorkbenchCardActions.copy(card.commandText) }
        Divider()
        Button("Run Again") { model.rerun(card) }.disabled(model.isRunning)
        if let command = card.command, RedisCommandTraits.explainCommand(for: command) != nil {
            Button("Explain") { model.explain(profile: false, command: command) }.disabled(model.isRunning)
            Button("Profile") { model.explain(profile: true, command: command) }.disabled(model.isRunning)
        }
        Button("Show Full Screen") { RedisWorkbenchCardSheet.show(card, model: model) }
        Divider()
        Button(card.isExpanded ? "Hide Result" : "Show Result") { card.isExpanded.toggle() }
        Button("Delete Result") { model.delete(card) }
    }
}

/// The header of a card, and of its full-screen sheet.
struct RedisWorkbenchCardHeader: View {
    let card: RedisWorkbenchCard
    let model: RedisWorkbenchModel
    let isFullScreen: Bool

    var body: some View {
        HStack(spacing: 6) {
            if !isFullScreen {
                Button {
                    card.isExpanded.toggle()
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .rotationEffect(.degrees(card.isExpanded ? 90 : 0))
                        .foregroundStyle(Theme.textSecondary)
                        .frame(width: 16, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(card.isExpanded ? "Hide the result" : "Show the result")
            }
            Image(systemName: card.isSuccess ? "checkmark.circle.fill" : "xmark.octagon.fill")
                .font(.system(size: 12))
                .foregroundStyle(card.isSuccess ? Theme.success : Theme.danger)
                .accessibilityLabel(card.statusDescription)
            if card.database != 0 {
                Text("db\(card.database)")
                    .font(.code(10.5, .semibold))
                    .foregroundStyle(Theme.textSecondary)
                    .padding(.horizontal, 4)
                    .background(RoundedRectangle(cornerRadius: 3).fill(Theme.hover))
            }
            Text(card.title)
                .font(card.run == nil ? .code(12) : .db(12, .semibold))
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(card.commandText)
            if card.isFromHistory {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.textTertiary)
                    .help("From the Workbench history")
                    .accessibilityLabel("From the history")
            }
            Spacer(minLength: 8)
            if (card.isExpanded || isFullScreen), card.choice.views.count > 1 {
                Picker("View", selection: Binding(get: { card.view }, set: { model.show($0, in: card) })) {
                    ForEach(card.choice.views, id: \.self) { view in
                        Text(view.displayName).tag(view)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()
                .help("How to show the result")
            }
            Text(meta)
                .font(.db(10.5))
                .foregroundStyle(Theme.textTertiary)
                .lineLimit(1)
                .help(metaHelp)
            HStack(spacing: 0) {
                IconButton(symbol: "doc.on.doc", help: "Copy the result", size: 22, iconSize: 11) { RedisWorkbenchCardActions.copy(card.copyText) }
                IconButton(symbol: "arrow.clockwise", help: "Run the command again", size: 22, iconSize: 11, isDisabled: model.isRunning) {
                    model.rerun(card)
                }
                if !isFullScreen {
                    IconButton(symbol: "arrow.up.left.and.arrow.down.right", help: "Show the result full screen", size: 22, iconSize: 10) {
                        RedisWorkbenchCardSheet.show(card, model: model)
                    }
                    IconButton(symbol: "trash", help: "Delete the result", size: 22, iconSize: 11) { model.delete(card) }
                }
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 34)
        .contentShape(Rectangle())
        .onTapGesture(count: 1) { if !isFullScreen { card.isExpanded.toggle() } }
    }

    /// "127.0.0.1:6379 · 0.42 ms · 14:03:22".
    private var meta: String {
        var parts: [String] = []
        if let node = card.node, model.connection.isCluster || model.connection.profile.deployment == .sentinel { parts.append(node.address) }
        if let result = card.result, !result.nodeResults.isEmpty { parts.append("\(result.nodeResults.count) primaries") }
        parts.append(RedisWorkbenchFormat.duration(card.roundTrip))
        parts.append(executedAt)
        return parts.joined(separator: " · ")
    }

    /// When it ran, as Settings ▸ Results writes Redis timestamps.
    private var executedAt: String {
        model.app?.settings.redisTimestamp(card.executedAt) ?? card.executedAt.formatted(date: .abbreviated, time: .standard)
    }

    private var metaHelp: String {
        var text = "Ran \(executedAt) in db\(card.database)"
        if let node = card.node { text += " on \(node.address)" }
        text += ". The round trip took \(RedisWorkbenchFormat.duration(card.roundTrip))"
        if card.batchCount > 1 { text += ", in a pipeline of \(card.batchCount) commands" }
        return text + "."
    }
}

/// The card's result, in the view chosen. A reply that can't be read for that view shows as text instead.
struct RedisWorkbenchCardBody: View {
    let card: RedisWorkbenchCard
    let model: RedisWorkbenchModel
    let fillsHeight: Bool

    var body: some View {
        switch card.view {
        case .text:
            text
        case .searchResults:
            if let table = searchTable {
                RedisSearchTableView(table: table, fillsHeight: fillsHeight)
            } else {
                fallback("a table")
            }
        case .indexInfo:
            if case .info(let info)? = card.searchReply {
                RedisIndexInfoView(info: info, fillsHeight: fillsHeight)
            } else {
                fallback("an index")
            }
        case .planTree:
            switch card.searchReply {
            case .plan(let node)?: RedisPlanTreeView(root: node, fillsHeight: fillsHeight)
            case .profile(let profile)?: RedisProfileView(profile: profile, fillsHeight: fillsHeight)
            default: fallback("a plan")
            }
        case .json:
            RedisJSONResultView(card: card, fillsHeight: fillsHeight)
        case .chart:
            if let series = card.chartSeries, !series.isEmpty {
                RedisTimeSeriesChart(series: series, sharesLabels: ["TS.MRANGE", "TS.MREVRANGE"].contains(card.command?.name ?? ""), fillsHeight: fillsHeight)
            } else {
                fallback("a chart")
            }
        case .clients:
            RedisClientsResultView(clients: card.clients, fillsHeight: fillsHeight)
        case .geoPoints:
            if let points = card.points, !points.isEmpty {
                RedisPlacesView(points: points, fillsHeight: fillsHeight)
            } else {
                fallback("places")
            }
        }
    }

    /// The table a search, aggregation, hybrid search or profile's results make.
    private var searchTable: RedisSearchTable? {
        switch card.searchReply {
        case .search(let result)?: result.table
        case .aggregate(let result)?: result.table
        case .hybrid(let result)?: result.table
        case .profile(let profile)?:
            switch profile.results {
            case .search(let result): result.table
            case .aggregate(let result): result.table
            case .hybrid(let result): result.table
            case .none: nil
            }
        default: nil
        }
    }

    @ViewBuilder private var text: some View {
        if let text = card.text(in: card.replyMode) {
            RedisResultText(text: text, color: card.isNotStored ? Theme.textSecondaryNS : (card.isSuccess || card.run != nil ? Theme.textPrimaryNS : Theme.dangerNS))
                .frame(height: fillsHeight ? nil : RedisResultText.height(of: text, limit: 320))
                .frame(maxHeight: fillsHeight ? .infinity : nil)
        } else {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Laying out a large reply…").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
            }
            .frame(maxWidth: .infinity, minHeight: 60)
        }
    }

    private func fallback(_ what: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("This reply can’t be shown as \(what), so here it is as text.")
                .font(.db(11))
                .foregroundStyle(Theme.textSecondary)
                .padding(.horizontal, 10)
                .padding(.top, 6)
            text
        }
    }
}

/// What a card's buttons do.
enum RedisWorkbenchCardActions {
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// A card shown full screen: a sheet as large as the window, with the card's header and its result at full size.
enum RedisWorkbenchCardSheet {
    static func show(_ card: RedisWorkbenchCard, model: RedisWorkbenchModel) {
        let closer = SheetCloser()
        let host = NSHostingController(rootView: RedisWorkbenchCardSheetView(card: card, model: model) { closer.close() })
        let sheet = NSWindow(contentViewController: host)
        sheet.title = card.title
        sheet.styleMask = [.titled, .closable, .resizable]
        closer.window = sheet
        let parent = model.hostWindow
        let size = parent.map { NSSize(width: max($0.frame.width - 80, 640), height: max($0.frame.height - 100, 420)) } ?? NSSize(width: 900, height: 640)
        sheet.setContentSize(size)
        if let parent { parent.beginSheet(sheet) } else { sheet.center(); sheet.makeKeyAndOrderFront(nil) }
    }
}

private struct RedisWorkbenchCardSheetView: View {
    let card: RedisWorkbenchCard
    let model: RedisWorkbenchModel
    let close: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            RedisWorkbenchCardHeader(card: card, model: model, isFullScreen: true)
                .background(Theme.bar)
            Divider()
            RedisWorkbenchCardBody(card: card, model: model, fillsHeight: true)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Theme.surface)
            Divider()
            HStack {
                Spacer()
                Button("Done", action: close).keyboardShortcut(.cancelAction)
            }
            .padding(10)
        }
        .frame(minWidth: 600, minHeight: 400)
    }
}
