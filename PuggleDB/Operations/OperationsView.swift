import AppKit
import PuggleDBKit
import SwiftUI

/// The toolbar's Operations button: an icon that fills with a ring as the running jobs progress, and a dot when they've
/// finished. Clicking it (or a job starting) shows the Operations popover.
final class OperationsToolbarItem: NSToolbarItem {
    private let model: OperationsModel
    private let popover = NSPopover()
    private var lastReveal = 0
    /// Whether a job that starts shows the popover from this item: with several windows open, only the frontmost's does.
    var revealsHere: () -> Bool = { true }

    init(identifier: NSToolbarItem.Identifier, model: OperationsModel) {
        self.model = model
        super.init(itemIdentifier: identifier)
        label = "Operations"
        paletteLabel = "Operations"
        toolTip = "Imports, Exports and Copies (⌥⌘O)"
        let host = NSHostingView(rootView: OperationsButton(model: model) { [weak self] in self?.togglePopover() })
        host.frame = NSRect(x: 0, y: 0, width: 38, height: 28)
        view = host
        popover.behavior = .transient
        popover.animates = true
        popover.contentViewController = NSHostingController(rootView: OperationsPopoverView(model: model) { [weak self] in
            self?.popover.performClose(nil)
        })
        lastReveal = model.revealRequest
        followReveals()
    }

    private func followReveals() {
        withObservationTracking {
            _ = model.revealRequest
        } onChange: { [weak self] in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if model.revealRequest != lastReveal {
                    lastReveal = model.revealRequest
                    if revealsHere() { showPopover() }
                }
                followReveals()
            }
        }
    }

    func togglePopover() {
        if popover.isShown { popover.performClose(nil) } else { showPopover() }
    }

    func showPopover() {
        guard let view, view.window?.isVisible == true, !popover.isShown else { return }
        popover.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
    }
}

private struct OperationsButton: View {
    let model: OperationsModel
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            ZStack {
                if model.hasRunning {
                    Circle()
                        .stroke(Theme.divider, lineWidth: 2.5)
                        .frame(width: 22, height: 22)
                    if let fraction = model.overallFraction {
                        Circle()
                            .trim(from: 0, to: max(fraction, 0.03))
                            .stroke(Theme.accent, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                            .frame(width: 22, height: 22)
                            .animation(.easeOut(duration: 0.25), value: fraction)
                    } else {
                        SpinningArc()
                    }
                }
                Image(systemName: "arrow.up.arrow.down")
                    .font(.system(size: model.hasRunning ? 10 : 14, weight: .medium))
                    .foregroundStyle(model.hasRunning ? Theme.accent : Theme.icon)
                if !model.hasRunning, model.operations.contains(where: { !$0.isRunning }) {
                    Circle().fill(Theme.accent).frame(width: 6, height: 6).offset(x: 10, y: -9)
                }
            }
            .frame(width: 34, height: 26)
            .background(RoundedRectangle(cornerRadius: 6).fill(hovering ? Theme.hover : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Imports, exports and copies (⌥⌘O)")
        .accessibilityLabel(model.hasRunning ? "Operations, \(model.running.count) running" : "Operations")
    }
}

/// An arc going round, for jobs that don't know how much there is.
private struct SpinningArc: View {
    @State private var angle = 0.0

    var body: some View {
        Circle()
            .trim(from: 0, to: 0.28)
            .stroke(Theme.accent, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
            .frame(width: 22, height: 22)
            .rotationEffect(.degrees(angle))
            .onAppear {
                withAnimation(.linear(duration: 1).repeatForever(autoreverses: false)) { angle = 360 }
            }
    }
}

/// The list of jobs: each with its progress or outcome, Stop while it runs, and Show in Finder or its issues after.
struct OperationsPopoverView: View {
    let model: OperationsModel
    var close: () -> Void = {}

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Operations").font(.db(13, .semibold))
                Spacer()
                if model.operations.contains(where: { !$0.isRunning }) {
                    Button("Clear") { model.clearFinished() }
                        .buttonStyle(.borderless)
                        .font(.db(12))
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            Divider()
            if model.operations.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "arrow.up.arrow.down.circle").font(.system(size: 26, weight: .light)).foregroundStyle(Theme.textTertiary)
                    Text("No Operations").font(.db(13, .semibold))
                    Text("Imports, exports, copies of collections and GridFS transfers show their progress here.")
                        .font(.db(11.5))
                        .foregroundStyle(Theme.textSecondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 260)
                }
                .padding(24)
                .frame(maxWidth: .infinity)
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(model.operations) { operation in
                            OperationRow(operation: operation, model: model, close: close)
                            Divider().padding(.leading, 46)
                        }
                    }
                }
                .frame(maxHeight: 420)
            }
        }
        .frame(width: 400)
    }
}

private struct OperationRow: View {
    let operation: OperationsModel.Operation
    let model: OperationsModel
    let close: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: operation.symbol)
                .font(.system(size: 15))
                .foregroundStyle(iconColor)
                .frame(width: 24, height: 24)
            VStack(alignment: .leading, spacing: 4) {
                Text(operation.title).font(.db(12.5, .semibold)).lineLimit(1)
                if let detail = operation.detail {
                    Text(detail).font(.db(11)).foregroundStyle(Theme.textSecondary).lineLimit(1).truncationMode(.middle)
                }
                if operation.isRunning {
                    if let fraction = operation.progress.fraction {
                        ProgressView(value: fraction).controlSize(.small)
                    } else {
                        ProgressView().progressViewStyle(.linear).controlSize(.small)
                    }
                }
                Text(operation.status)
                    .font(.db(11))
                    .foregroundStyle(statusColor)
                    .lineLimit(3)
                    .textSelection(.enabled)
                HStack(spacing: 12) {
                    if operation.hasDetails {
                        Button(operation.showsDetails ? "Hide Details" : "Show Details") {
                            withAnimation(.easeOut(duration: 0.15)) { operation.showsDetails.toggle() }
                        }
                        .help("Each file’s own progress")
                    }
                    if let report = operation.report, !report.issues.isEmpty || TransferReportSheet.listsParts(report, unit: operation.unit) {
                        Button(reportLinkTitle(report)) {
                            close()
                            TransferReportSheet.show(report, title: operation.title, unit: operation.unit, partsTitle: operation.partsTitle)
                        }
                    }
                }
                .buttonStyle(.link)
                .font(.db(11))
                if operation.hasDetails, operation.showsDetails {
                    OperationPartsList(operation: operation)
                        .padding(.top, 2)
                }
            }
            Spacer(minLength: 4)
            HStack(spacing: 2) {
                if operation.isRunning {
                    Button("Cancel") { operation.stop() }
                        .controlSize(.small)
                        .disabled(operation.isStopping)
                        .help("Cancel: it ends after the batch it’s writing, and what it has written stays")
                } else {
                    if let output = operation.report?.output {
                        IconButton(symbol: "magnifyingglass.circle.fill", help: "Show in Finder", size: 22, iconSize: 14, tint: Theme.accent) {
                            NSWorkspace.shared.activateFileViewerSelecting([output])
                        }
                    }
                    if hovering {
                        IconButton(symbol: "xmark", help: "Remove from the List", size: 22, iconSize: 10, tint: Theme.textTertiary) {
                            model.remove(operation)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .accessibilityElement(children: .contain)
    }

    /// The report sheet's link: "Show Report…" beside Show Details, which already shows each file.
    private func reportLinkTitle(_ report: TransferReport) -> String {
        if report.failed + report.skipped > 0, !report.issues.isEmpty { return "Show Issues…" }
        return operation.hasDetails ? "Show Report…" : "Show Details…"
    }

    private var iconColor: Color {
        switch operation.state {
        case .running: Theme.accent
        case .finished(let report): report.failed > 0 ? Theme.warning : Theme.success
        case .failed: Theme.danger
        }
    }

    private var statusColor: Color {
        switch operation.state {
        case .running: Theme.textSecondary
        case .finished(let report): report.failed > 0 ? Theme.warning : Theme.textSecondary
        case .failed: Theme.danger
        }
    }
}

/// Show Details for a job of several files: each file with how far it has got, in the job's order, and Cancel beside
/// those waiting or running.
private struct OperationPartsList: View {
    let operation: OperationsModel.Operation

    /// Rows shown before the list scrolls.
    private static let visibleRows = 6

    var body: some View {
        if operation.progress.parts.count > Self.visibleRows {
            ScrollView { rows }.frame(height: CGFloat(Self.visibleRows) * 40)
        } else {
            rows
        }
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(operation.progress.parts) { part in OperationPartRow(part: part, operation: operation) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct OperationPartRow: View {
    let part: TransferProgress.Part
    let operation: OperationsModel.Operation

    /// Cancel was asked for this file, or the whole job, and it hasn't ended yet.
    private var isCancelling: Bool {
        guard OperationPartText.isUnderway(part) else { return false }
        return operation.cancelledParts.contains(part.id) || operation.isStopping
    }

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: OperationPartText.symbol(part, isCancelling: isCancelling))
                .font(.system(size: 11))
                .foregroundStyle(tint)
                .frame(width: 14)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    Text(part.name).font(.db(11.5)).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    if let size = part.expectedBytes { Text(size.fileSize).font(.db(10.5)).foregroundStyle(Theme.textTertiary) }
                    if operation.isRunning, OperationPartText.isUnderway(part), !isCancelling {
                        Button("Cancel") { operation.cancel(part: part.id) }
                            .buttonStyle(.link)
                            .font(.db(10.5))
                            .help(part.state == .running ? "Cancel this file: it ends after the batch it’s writing, and what it has written stays"
                                  : "Cancel this file before it starts")
                    }
                }
                if part.state == .running, !isCancelling {
                    if let fraction = part.fraction {
                        ProgressView(value: fraction).controlSize(.mini)
                    } else {
                        ProgressView().progressViewStyle(.linear).controlSize(.mini)
                    }
                }
                Text(OperationPartText.status(part, unit: operation.unit, isCancelling: isCancelling))
                    .font(.db(10.5))
                    .foregroundStyle(statusTint)
                    .lineLimit(2)
                    .textSelection(.enabled)
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var tint: Color {
        if isCancelling { return Theme.textTertiary }
        switch part.state {
        case .waiting, .notRun, .cancelled, .stopped: return Theme.textTertiary
        case .running: return Theme.accent
        case .finished: return part.failed > 0 ? Theme.warning : Theme.success
        case .failed: return Theme.danger
        }
    }

    private var statusTint: Color {
        switch part.state {
        case .failed: Theme.danger
        case .finished where part.failed > 0: Theme.warning
        default: Theme.textSecondary
        }
    }
}

/// What Show Details says about one file of a job of several.
enum OperationPartText {
    /// Waiting or running: Cancel can still reach it.
    static func isUnderway(_ part: TransferProgress.Part) -> Bool {
        switch part.state {
        case .waiting, .running: true
        default: false
        }
    }

    /// "Waiting for orders-1.csv to go first", "12 MB of 40 MB · 3,200 documents", "Done: 4,000 documents, 2 skipped",
    /// "Cancelled after 1,200 documents". `isCancelling`: Cancel was asked for it and it hasn't ended yet.
    static func status(_ part: TransferProgress.Part, unit: OperationUnit, isCancelling: Bool = false) -> String {
        if isCancelling, isUnderway(part) {
            // A file not started never will be; one running ends after its batch.
            return part.state == .running ? "Cancelling…" : "Cancelled before it started"
        }
        switch part.state {
        case .waiting(let after?): return "Waiting for \(after) to go first"
        case .waiting: return "Waiting to start"
        case .running:
            var parts: [String] = []
            if let expected = part.expectedBytes, expected > 0, part.bytes > 0 {
                parts.append("\(part.bytes.fileSize) of \(expected.fileSize)")
            }
            if part.documents > 0 { parts.append(unit.count(part.documents)) }
            return parts.isEmpty ? "Starting…" : parts.joined(separator: " · ")
        case .finished:
            return "Done: " + counts(part, unit: unit)
        case .cancelled(started: false):
            return "Cancelled before it started"
        case .cancelled:
            return "Cancelled after " + counts(part, unit: unit)
        case .stopped(let failing):
            return "Stopped after \(counts(part, unit: unit)), at the first failure, in \(failing)"
        case .failed(let message), .notRun(let message):
            return message
        }
    }

    /// "4,000 documents, 2 skipped, 1 failed".
    private static func counts(_ part: TransferProgress.Part, unit: OperationUnit) -> String {
        var text = unit.count(part.documents)
        if part.skipped > 0 { text += ", \(part.skipped.formatted()) skipped" }
        if part.failed > 0 { text += ", \(part.failed.formatted()) failed" }
        return text
    }

    static func symbol(_ part: TransferProgress.Part, isCancelling: Bool = false) -> String {
        if isCancelling, isUnderway(part) { return part.state == .running ? "arrow.down.circle" : "xmark.circle" }
        switch part.state {
        case .waiting: return "clock"
        case .running: return "arrow.down.circle"
        case .finished: return part.failed > 0 ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"
        case .cancelled: return "xmark.circle"
        case .stopped: return "stop.circle"
        case .failed: return "xmark.octagon.fill"
        case .notRun: return "minus.circle"
        }
    }
}

/// The Operations list in a window of its own, for when the toolbar doesn't show its button.
@MainActor
enum OperationsWindow {
    private static var window: NSWindow?

    static func show(_ model: OperationsModel) {
        if window == nil {
            let panel = NSPanel(contentViewController: NSHostingController(rootView: OperationsPopoverView(model: model)))
            panel.title = "Operations"
            panel.styleMask = [.titled, .closable, .utilityWindow]
            panel.isFloatingPanel = false
            panel.hidesOnDeactivate = false
            panel.isReleasedWhenClosed = false
            panel.center()
            window = panel
        }
        window?.makeKeyAndOrderFront(nil)
    }
}

/// What a finished job did, in full: its numbers, each collection's (or for a copy of Redis keys, how many went each
/// way), and every issue it kept.
@MainActor
enum TransferReportSheet {
    /// Whether the report lists its parts: a job of several collections or tables, or a copy of Redis keys (whose parts
    /// say how the keys went: with COPY, whole, or by type).
    static func listsParts(_ report: TransferReport, unit: OperationUnit) -> Bool {
        report.parts.count > 1 || (unit == .keys && !report.parts.isEmpty)
    }

    /// The heading over the parts: what they are for the job's unit.
    static func partsTitle(_ unit: OperationUnit) -> String {
        switch unit {
        case .documents: "Collections"
        case .rows: "Tables"
        case .keys: "How the Keys Went"
        default: "Parts"
        }
    }

    /// `partsTitle` heads the parts when they aren't the unit's: "Files", for an import of several files. `notes` are
    /// sentences about how the job went, under its numbers (a MySQL import's load method and the server's notes).
    static func show(_ report: TransferReport, title: String, unit: OperationUnit = .documents, partsTitle: String? = nil, notes: [String] = []) {
        let closer = SheetCloser()
        let host = NSHostingController(rootView: TransferReportView(report: report, title: title, unit: unit, partsTitle: partsTitle, notes: notes,
                                                                    closer: closer))
        let window = NSWindow(contentViewController: host)
        window.title = title
        window.styleMask = [.titled, .closable, .resizable]
        window.setContentSize(NSSize(width: 560, height: 460))
        closer.window = window
        let parent = DatabaseWindowController.frontmost?.window
        if let parent { parent.beginSheet(window) } else { window.center(); window.makeKeyAndOrderFront(nil) }
    }
}

private struct TransferReportView: View {
    let report: TransferReport
    let title: String
    let unit: OperationUnit
    let partsTitle: String?
    var notes: [String] = []
    let closer: SheetCloser

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.db(15, .semibold))
                Text(OperationsModel.Operation.reportText(report, unit: unit)).font(.db(12)).foregroundStyle(Theme.textSecondary)
                ForEach(notes.indices, id: \.self) { index in
                    Text(notes[index]).font(.db(12)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(16)
            Divider()
            List {
                if TransferReportSheet.listsParts(report, unit: unit) {
                    Section(partsTitle ?? TransferReportSheet.partsTitle(unit)) {
                        ForEach(report.parts.indices.map { "part \($0)" }, id: \.self) { key in
                            let part = report.parts[Int(key.dropFirst(5)) ?? 0]
                            HStack(alignment: .firstTextBaseline) {
                                Text(part.name).font(.db(12))
                                Spacer()
                                Text(partText(part)).font(.db(11.5)).foregroundStyle(part.problem == nil ? Theme.textSecondary : Theme.warning)
                                    .multilineTextAlignment(.trailing)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
                if !report.issues.isEmpty {
                    Section(report.failed + report.skipped > report.issues.count
                            ? "Issues (the first \(report.issues.count))" : "Issues") {
                        ForEach(report.issues.indices.map { "issue \($0)" }, id: \.self) { key in
                            let issue = report.issues[Int(key.dropFirst(6)) ?? 0]
                            VStack(alignment: .leading, spacing: 2) {
                                Text(issue.location).font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
                                Text(issue.message).font(.db(12)).textSelection(.enabled)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            }
            .listStyle(.inset)
            Divider()
            HStack {
                Button("Copy Report") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
                Spacer()
                Button("Done") { closer.close() }.keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(minWidth: 440, minHeight: 320)
    }

    private func partText(_ part: TransferReport.Part) -> String {
        if let problem = part.problem, part.documents == 0 { return problem }
        var text = unit.count(part.documents)
        if part.skipped > 0 { text += ", \(part.skipped.formatted()) skipped" }
        if part.failed > 0 { text += ", \(part.failed.formatted()) failed" }
        if let problem = part.problem { text += ". " + problem }
        return text
    }

    private var text: String {
        var lines = [title, OperationsModel.Operation.reportText(report, unit: unit)] + notes
        for part in report.parts where TransferReportSheet.listsParts(report, unit: unit) { lines.append("\(part.name): \(partText(part))") }
        for issue in report.issues { lines.append("\(issue.location): \(issue.message)") }
        return lines.joined(separator: "\n")
    }
}
