import AppKit
import PuggleDBKit
import SwiftUI

/// Output: what ran, in order. Each statement shows the time it started, its first line, and under it its command tag
/// ("UPDATE 3") and how long it took, or its error with where it happened, then the notices it raised (RAISE NOTICE
/// and the like). PuggleDB's own notes are gray. It can be selected and copied, not edited.
struct PostgresConsoleOutputView: NSViewRepresentable {
    let entries: [PostgresLogEntry]

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        guard let textView = scroll.documentView as? NSTextView else { return scroll }
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = true
        textView.font = Theme.codeFont(12)
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.backgroundColor = Theme.surfaceNS
        textView.usesFindBar = true
        textView.setAccessibilityLabel("Console output")
        scroll.borderType = .noBorder
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let textView = scroll.documentView as? NSTextView, let storage = textView.textStorage else { return }
        let coordinator = context.coordinator
        // Entries are added at the end, and only the last ones change (a statement finishing): what's shown is kept
        // up to the first entry that differs, and the rest written again.
        var same = 0
        while same < min(entries.count, coordinator.shown.count), entries[same].id == coordinator.shown[same].id,
              entries[same].revision == coordinator.shown[same].revision {
            same += 1
        }
        guard same < entries.count || same < coordinator.shown.count else { return }
        let wasAtEnd = scroll.documentVisibleRect.maxY >= textView.bounds.maxY - 24
        let added = entries.count > coordinator.shown.count
        storage.beginEditing()
        if same < coordinator.shown.count {
            let start = coordinator.shown[same].location
            storage.deleteCharacters(in: NSRange(location: start, length: storage.length - start))
            coordinator.shown.removeLast(coordinator.shown.count - same)
        }
        for entry in entries.dropFirst(same) {
            let location = storage.length
            storage.append(Self.render(entry, first: location == 0))
            coordinator.shown.append((entry.id, entry.revision, location))
        }
        storage.endEditing()
        // New entries come into view; a running statement's changes only while the end is in view.
        if wasAtEnd || added { textView.scrollToEndOfDocument(nil) }
    }

    final class Coordinator {
        /// Each entry shown, its revision, and where its text starts.
        var shown: [(id: UUID, revision: Int, location: Int)] = []
    }

    // MARK: Writing an entry

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    private static let font = Theme.codeFont(12)
    private static let smallFont = Theme.codeFont(11.5)
    private static let boldFont = Theme.codeFont(12, .semibold)
    /// Where everything after the time starts, so wrapped lines and the lines under a statement line up.
    private static let indent = ("00:00:00  " as NSString).size(withAttributes: [.font: smallFont]).width

    private static func paragraph(first: Bool, head: Bool) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.headIndent = indent
        style.firstLineHeadIndent = head ? 0 : indent
        style.paragraphSpacingBefore = head && !first ? 7 : 1
        style.lineBreakMode = .byWordWrapping
        return style
    }

    static func render(_ entry: PostgresLogEntry, first: Bool) -> NSAttributedString {
        let text = NSMutableAttributedString()
        let head = paragraph(first: first, head: true)
        let body = paragraph(first: first, head: false)
        func add(_ string: String, _ font: NSFont, _ color: NSColor, _ style: NSParagraphStyle) {
            text.append(NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style]))
        }
        add(timeFormatter.string(from: entry.time) + "  ", smallFont, Theme.textTertiaryNS, head)
        switch entry.status {
        case .note:
            if entry.text.isEmpty, let notice = entry.notices.first {
                add(PostgresConsoleText.noticeText(notice) + "\n", font, noticeColor(notice), head)
                return text
            }
            add(entry.text + "\n", smallFont, Theme.textSecondaryNS, head)
            return text
        case .failed(let failure) where entry.text.isEmpty:
            add(failure.message + "\n", smallFont, Theme.dangerNS, head)
            return text
        default:
            break
        }
        add(entry.text, boldFont, Theme.textPrimaryNS, head)
        if let line = entry.line { add("   line \(line)", smallFont, Theme.textTertiaryNS, head) }
        add("\n", smallFont, Theme.textTertiaryNS, head)
        let duration = entry.duration.map { " · " + PostgresConsoleText.duration($0) } ?? ""
        switch entry.status {
        case .running:
            add("Running…\n", smallFont, Theme.textTertiaryNS, body)
        case .succeeded(let tag):
            add(tag, boldFont, successNS, body)
            add(duration, smallFont, Theme.textTertiaryNS, body)
            if !entry.resultTitles.isEmpty {
                add("  → " + entry.resultTitles.joined(separator: ", "), smallFont, Theme.accentNS, body)
            }
            add("\n", smallFont, Theme.textTertiaryNS, body)
        case .failed(let failure):
            add("ERROR" + (failure.code.map { " " + $0 } ?? "") + ": ", boldFont, Theme.dangerNS, body)
            add(failure.message, font, Theme.dangerNS, body)
            add(duration + "\n", smallFont, Theme.textTertiaryNS, body)
            for detail in failure.details { add(detail + "\n", smallFont, Theme.textSecondaryNS, body) }
        case .stopped:
            add("Stopped", boldFont, warningNS, body)
            add(duration + "\n", smallFont, Theme.textTertiaryNS, body)
        case .refused(let reason):
            add("Not run: " + reason + "\n", font, Theme.dangerNS, body)
        case .note:
            break
        }
        for notice in entry.notices {
            add(PostgresConsoleText.noticeText(notice) + "\n", smallFont, noticeColor(notice), body)
        }
        if entry.droppedNotices > 0 {
            add("…and \(entry.droppedNotices.formatted()) more notices.\n", smallFont, Theme.textTertiaryNS, body)
        }
        return text
    }

    private static let successNS = Theme.dynamicNS(light: 0x188038, dark: 0x81C995)
    private static let warningNS = Theme.dynamicNS(light: 0xA05A00, dark: 0xF6C26B)

    private static func noticeColor(_ notice: PGNotice) -> NSColor {
        switch notice.severity {
        case "WARNING": warningNS
        case "ERROR", "FATAL", "PANIC": Theme.dangerNS
        default: Theme.textSecondaryNS
        }
    }
}
