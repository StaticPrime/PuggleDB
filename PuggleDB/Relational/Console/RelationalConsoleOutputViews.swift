import AppKit
import PuggleDBKit
import SwiftUI

// MARK: - Messages

/// The Messages pane: what the server said, in order, in the kind's own form. An error's header ("Msg 208, Level 16,
/// State 1, Line 3") is a link to its line in the script; counts and notes are quieter, errors red. It can be selected,
/// searched (⌘F) and copied, not edited.
struct RelationalConsoleMessagesView: View {
    let model: RelationalConsoleModel

    var body: some View {
        RelationalConsoleMessagesText(messages: model.messages) { line in model.selectLine(line) }
    }
}

/// The messages' text view.
private struct RelationalConsoleMessagesText: NSViewRepresentable {
    let messages: [RelationalConsoleMessage]
    let goToLine: (Int) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.borderType = .noBorder
        guard let textView = scroll.documentView as? NSTextView else { return scroll }
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = true
        textView.font = Theme.codeFont(12)
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.backgroundColor = Theme.surfaceNS
        textView.usesFindBar = true
        textView.delegate = context.coordinator
        textView.linkTextAttributes = [.foregroundColor: Theme.dangerNS, .underlineStyle: NSUnderlineStyle.single.rawValue,
                                       .cursor: NSCursor.pointingHand]
        textView.setAccessibilityLabel("Messages")
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let textView = scroll.documentView as? NSTextView, let storage = textView.textStorage else { return }
        let coordinator = context.coordinator
        coordinator.goToLine = goToLine
        let ids = messages.map(\.id)
        guard ids != coordinator.shown else { return }
        let wasAtEnd = scroll.documentVisibleRect.maxY >= textView.bounds.maxY - 24
        storage.beginEditing()
        if ids.starts(with: coordinator.shown) {
            for message in messages.dropFirst(coordinator.shown.count) { storage.append(Self.render(message)) }
        } else {
            storage.setAttributedString(NSAttributedString())
            for message in messages { storage.append(Self.render(message)) }
        }
        storage.endEditing()
        coordinator.shown = ids
        if wasAtEnd || coordinator.shown.count <= 1 { textView.scrollToLastLine() }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var shown: [UUID] = []
        var goToLine: ((Int) -> Void)?

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            guard let url = link as? URL ?? (link as? String).flatMap(URL.init(string:)), url.scheme == "puggledb-line",
                  let line = Int(url.absoluteString.dropFirst("puggledb-line:".count)) else { return false }
            MainActor.assumeIsolated { goToLine?(line) }
            return true
        }
    }

    private static let font = Theme.codeFont(12)
    private static let boldFont = Theme.codeFont(12, .semibold)
    private static let successNS = Theme.dynamicNS(light: 0x188038, dark: 0x81C995)

    /// One message, ending with a line break.
    static func render(_ message: RelationalConsoleMessage) -> NSAttributedString {
        let text = NSMutableAttributedString()
        let style = NSMutableParagraphStyle()
        style.paragraphSpacingBefore = message.header == nil ? 0 : 4
        func add(_ string: String, _ font: NSFont, _ color: NSColor, link: URL? = nil) {
            var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .paragraphStyle: style]
            if let link { attributes[.link] = link }
            text.append(NSAttributedString(string: string, attributes: attributes))
        }
        if let header = message.header {
            add(header, boldFont, Theme.dangerNS, link: message.line.flatMap { URL(string: "puggledb-line:\($0)") })
            add("\n", font, Theme.dangerNS)
        }
        switch message.kind {
        case .error: add(message.text, font, Theme.dangerNS)
        case .text: add(message.text, font, Theme.textPrimaryNS)
        case .count: add(message.text, font, Theme.textSecondaryNS)
        case .note: add(message.text, font, Theme.textSecondaryNS)
        case .success: add(message.text, font, successNS)
        case .completion: add(message.text, font, Theme.textTertiaryNS)
        }
        add("\n", font, Theme.textPrimaryNS)
        return text
    }
}

// MARK: - Results as Text

/// Results as Text: the run's results laid out in columns, with its messages where they came, as one text to read,
/// search and copy.
struct RelationalConsoleTranscriptView: View {
    let model: RelationalConsoleModel

    var body: some View {
        let revision = model.outputRevision
        RelationalConsoleTextOutput(revision: revision) { model.transcriptText }
    }
}

/// A text view of monospaced lines that scroll sideways rather than wrap; the text is made again only when `revision`
/// changes.
private struct RelationalConsoleTextOutput: NSViewRepresentable {
    let revision: Int
    let text: () -> String

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.drawsBackground = true
        scroll.backgroundColor = Theme.surfaceNS
        // TextKit 1: TextKit 2 draws a text view wider than its scroll view shifted sideways, cutting off the lines' starts.
        let textView = NSTextView(usingTextLayoutManager: false)
        textView.autoresizingMask = [.width]
        textView.minSize = .zero
        textView.isVerticallyResizable = true
        scroll.documentView = textView
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.font = Theme.codeFont(12)
        textView.textColor = Theme.textPrimaryNS
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.backgroundColor = Theme.surfaceNS
        textView.usesFindBar = true
        textView.isHorizontallyResizable = true
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        textView.setAccessibilityLabel("Results as text")
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let textView = scroll.documentView as? NSTextView, context.coordinator.revision != revision else { return }
        context.coordinator.revision = revision
        let wasAtEnd = scroll.documentVisibleRect.maxY >= textView.bounds.maxY - 24
        textView.string = text()
        if wasAtEnd { textView.scrollToLastLine() }
    }

    final class Coordinator {
        var revision = -1
    }
}

private extension NSTextView {
    /// Scrolls down to the last line on the next turn, once the view has its new size, staying as far across as it was:
    /// scrolling to a range lays the text out first (which scrolling to the end doesn't), but follows a long line sideways.
    func scrollToLastLine() {
        DispatchQueue.main.async { [weak self] in
            guard let self, let scroll = enclosingScrollView else { return }
            let clip = scroll.contentView
            let across = clip.bounds.origin.x
            scrollRangeToVisible(NSRange(location: (string as NSString).length, length: 0))
            guard clip.bounds.origin.x != across else { return }
            clip.scroll(to: NSPoint(x: across, y: clip.bounds.origin.y))
            scroll.reflectScrolledClipView(clip)
        }
    }
}

// MARK: - A result

/// One result set: how many rows (and whether they're still coming, or weren't all kept), Copy as… and Export…, and
/// the shared grid.
struct RelationalConsoleResultView: View {
    let result: RelationalConsoleResult
    let model: RelationalConsoleModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(result.rowsReadout)
                    .font(.db(12))
                    .monospacedDigit()
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize()
                if !result.isFinished { ProgressView().controlSize(.small) }
                if result.isCut, result.isFinished {
                    Text("Only the rows shown were kept.")
                        .font(.db(11.5))
                        .foregroundStyle(Theme.textTertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Menu {
                    ForEach(RelationalCopyFormat.allCases, id: \.self) { format in
                        Button("Copy as \(format.title)") { copy(format) }
                    }
                } label: {
                    Label("Copy", systemImage: "doc.on.doc").font(.db(12))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(result.rowCount == 0)
                .help("Copy the selected rows, or every row kept, as CSV, TSV, JSON, SQL INSERTs, Markdown or HTML")
                .accessibilityLabel("Copy")
                Button {
                    RelationalExportSheet.show(model.exportChoices(), name: model.exportName, connection: model.connection, over: model.hostWindow)
                } label: {
                    Label("Export…", systemImage: "square.and.arrow.up").font(.db(12))
                }
                .buttonStyle(.borderless)
                .fixedSize()
                .disabled(result.rowCount == 0 || model.connection.session == nil)
                .help("Export the rows to a file or the clipboard (⇧⌘X)")
            }
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background(Theme.surface)
            Divider()
            if result.columns.isEmpty {
                EmptyStateView(symbol: "tablecells", title: "No Columns", message: "The statement returned rows without columns.")
            } else {
                RelationalResultsGrid(model: result.grid)
            }
        }
        .onAppear {
            result.grid.hostWindow = model.hostWindow
            // Not before rows come: the grid sizes its columns to the first rows it's given.
            if result.isFinished || !result.rows.isEmpty { result.showRows() }
        }
    }

    private func copy(_ format: RelationalCopyFormat) {
        let indexes = result.grid.selectedRows.isEmpty ? IndexSet(result.grid.rows.indices) : result.grid.selectedRows
        let text = result.grid.text(rows: indexes, format: format)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

// MARK: - Client statistics

/// Client Statistics: each run's figures as a trial, the newest first, beside their average; an arrow says whether a
/// figure went up or down since the run before (green when a time or a network figure went down).
struct RelationalConsoleStatisticsView: View {
    let model: RelationalConsoleModel

    var body: some View {
        if model.trials.isEmpty {
            EmptyStateView(symbol: "chart.bar.xaxis", title: "Client Statistics",
                           message: model.includesClientStatistics
                               ? "Run a statement: each run’s figures are kept as a trial, the last ten side by side with their average."
                               : "Turn on Query ▸ Include Client Statistics, then run a statement: each run’s figures are kept as a trial.")
        } else {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Text(model.trials.count == 1 ? "1 trial" : "\(model.trials.count) trials, the newest first")
                        .font(.db(12))
                        .foregroundStyle(Theme.textSecondary)
                    Spacer()
                    Button("Reset") { model.resetClientStatistics() }
                        .controlSize(.small)
                        .help("Start the trials and their average over (Query ▸ Reset Client Statistics)")
                }
                .padding(.horizontal, 10)
                .frame(height: 32)
                Divider()
                ScrollView([.horizontal, .vertical]) {
                    grid.padding(12)
                }
            }
        }
    }

    private var trials: [RelationalConsoleTrial] { model.trials.reversed() }

    private var grid: some View {
        let statistics = RelationalConsoleStatistic.all
        let sections = statistics.reduce(into: [String]()) { if !$0.contains($1.section) { $0.append($1.section) } }
        return Grid(alignment: .trailing, horizontalSpacing: 18, verticalSpacing: 5) {
            GridRow {
                Text("").gridColumnAlignment(.leading)
                ForEach(trials) { trial in Text("Trial \(trial.number)").font(.db(11.5, .semibold)) }
                Text("Average").font(.db(11.5, .semibold))
            }
            GridRow {
                Text("When it ran").font(.db(12)).foregroundStyle(Theme.textSecondary)
                ForEach(trials) { trial in Text(trial.time.formatted(date: .omitted, time: .standard)).font(.code(11.5)).monospacedDigit() }
                Text("")
            }
            ForEach(sections, id: \.self) { section in
                GridRow {
                    Text(section).font(.db(12, .semibold)).foregroundStyle(Theme.textPrimary).padding(.top, 6)
                }
                ForEach(statistics.filter { $0.section == section }) { statistic in
                    GridRow {
                        Text(statistic.title).font(.db(12)).foregroundStyle(Theme.textSecondary)
                        ForEach(Array(trials.enumerated()), id: \.element.id) { index, trial in
                            cell(statistic, trial: trial, before: trials.indices.contains(index + 1) ? trials[index + 1] : nil)
                        }
                        Text(statistic.text(average(statistic))).font(.code(11.5)).monospacedDigit()
                    }
                }
            }
        }
    }

    private func cell(_ statistic: RelationalConsoleStatistic, trial: RelationalConsoleTrial, before: RelationalConsoleTrial?) -> some View {
        let value = statistic.value(trial.counters)
        let previous = before.map { statistic.value($0.counters) }
        let (arrow, color): (String, Color) = {
            guard let previous, previous != value else { return ("→", Theme.textTertiary) }
            let lowerIsBetter = statistic.section != "Statements"
            let better = lowerIsBetter ? value < previous : false
            let tint: Color = statistic.section == "Statements" ? Theme.textTertiary : (better ? Theme.success : Theme.danger)
            return (value > previous ? "↑" : "↓", tint)
        }()
        return HStack(spacing: 3) {
            Text(statistic.text(value)).font(.code(11.5)).monospacedDigit()
            Text(arrow).font(.db(11)).foregroundStyle(color)
        }
        .accessibilityElement(children: .combine)
    }

    private func average(_ statistic: RelationalConsoleStatistic) -> Double {
        let values = model.trials.map { statistic.value($0.counters) }
        return values.isEmpty ? 0 : values.reduce(0, +) / Double(values.count)
    }
}

// MARK: - Query Code

/// Query Code: the statement at the cursor (or the selection's) as a program in the language chosen, connecting with
/// the connection's settings and never its secrets, to copy into an application.
struct RelationalConsoleQueryCodeView: View {
    let model: RelationalConsoleModel

    var body: some View {
        let languages = model.support?.queryCodeLanguages ?? []
        let code = model.queryCode
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Picker("Language", selection: Binding(get: { model.queryCodeLanguage.isEmpty ? (languages.first?.id ?? "") : model.queryCodeLanguage },
                                                      set: { model.setQueryCodeLanguage($0) })) {
                    ForEach(languages) { language in Text(language.title).tag(language.id) }
                }
                .labelsHidden()
                .fixedSize()
                .help("The language to write the statement in")
                Text("The statement at the cursor, or the selection")
                    .font(.db(11.5))
                    .foregroundStyle(Theme.textTertiary)
                Spacer()
                BarButton(title: "Copy Code", symbol: "doc.on.doc", help: "Copy the code", isDisabled: code == nil) {
                    guard let code else { return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(code, forType: .string)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(Theme.surface)
            Divider()
            if let code {
                CodeEditor(text: .constant(code), isEditable: false, wraps: false, highlights: false)
            } else {
                EmptyStateView(symbol: "chevron.left.forwardslash.chevron.right", title: "No Statement",
                               message: "Query Code writes out the statement at the cursor, or the selection’s first \(model.words.unit).")
            }
        }
    }
}
