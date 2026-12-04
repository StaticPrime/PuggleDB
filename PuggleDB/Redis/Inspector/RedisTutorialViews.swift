import AppKit
import PuggleDBKit
import SwiftUI

/// A tutorial page's blocks, drawn natively: headings, paragraphs (with emphasis, code and links), lists, quotes, tables,
/// rules, other code, and Redis blocks with Copy and Run. Images are only ever a tutorial's own files; a picture from
/// the network is never loaded, its description shows instead.
struct RedisTutorialBlocks: View {
    let blocks: [RedisTutorialBlock]
    /// Where these blocks are (tutorial, page, and the list or quote they're in), for each Redis block's key.
    let path: String
    let context: RedisTutorialContext

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                RedisTutorialBlockView(block: block, key: path + "/" + String(index), context: context)
            }
        }
    }
}

private struct RedisTutorialBlockView: View {
    let block: RedisTutorialBlock
    let key: String
    let context: RedisTutorialContext

    var body: some View {
        switch block {
        case .heading(let level, let text):
            Text(RedisTutorialText.attributed(text))
                .font(level <= 1 ? .db(18, .bold) : level == 2 ? .db(14.5, .semibold) : .db(13, .semibold))
                .foregroundStyle(Theme.textPrimary)
                .padding(.top, level <= 2 ? 4 : 0)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
        case .paragraph(let inlines):
            Text(RedisTutorialText.attributed(inlines))
                .font(.db(12.5))
                .foregroundStyle(Theme.textPrimary)
                .lineSpacing(2)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        case .list(let ordered, let start, let items):
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(ordered ? "\(start + index)." : "•").font(.db(12.5)).foregroundStyle(Theme.textSecondary)
                        RedisTutorialBlocks(blocks: item, path: key + "/" + String(index), context: context)
                    }
                }
            }
        case .quote(let inner):
            HStack(alignment: .top, spacing: 8) {
                RoundedRectangle(cornerRadius: 1.5).fill(Theme.accent.opacity(0.6)).frame(width: 3)
                RedisTutorialBlocks(blocks: inner, path: key, context: context)
            }
        case .code(_, let text):
            Text(text)
                .font(.code(11.5))
                .foregroundStyle(Theme.textPrimary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6).fill(Theme.hover))
        case .redis(let code):
            RedisTutorialCodeBlockView(block: code, key: key, context: context)
        case .image(let image):
            RedisTutorialImageView(image: image)
        case .table(let header, let rows):
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                GridRow {
                    ForEach(Array(header.enumerated()), id: \.offset) { _, cell in
                        Text(RedisTutorialText.attributed(cell)).font(.db(12, .semibold))
                    }
                }
                Divider()
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    GridRow {
                        ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                            Text(RedisTutorialText.attributed(cell)).font(.db(12))
                        }
                    }
                }
            }
            .foregroundStyle(Theme.textPrimary)
        case .rule:
            Divider()
        }
    }
}

/// An image: never one from the network (its description shows instead).
private struct RedisTutorialImageView: View {
    let image: RedisTutorialImage

    var body: some View {
        Label(image.alt.isEmpty ? "A picture" : image.alt, systemImage: "photo")
            .font(.db(11.5))
            .foregroundStyle(Theme.textSecondary)
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.divider))
    }
}

/// A block of Redis commands: its label, Copy and Run, and the commands colored as the Workbench colors them. Run shows
/// that it's running, then a check mark (or what went wrong).
private struct RedisTutorialCodeBlockView: View {
    let block: RedisTutorialCodeBlock
    let key: String
    let context: RedisTutorialContext

    var body: some View {
        let connection = context.inspector.connection
        let reason = RedisTutorialsModel.reasonNotToRun(on: connection, needs: context.needs)
        let state = context.model.runStates[key]
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text(block.label ?? "Commands")
                    .font(.db(11.5, .semibold))
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 6)
                switch state {
                case .running?: ProgressView().controlSize(.mini)
                case .done?: Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.success).accessibilityLabel("Done")
                case .failed(let message)?:
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.warning).help(message).accessibilityLabel(message)
                case nil: EmptyView()
                }
                IconButton(symbol: "doc.on.doc", help: "Copy the commands", size: 22, iconSize: 11) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(block.copyText, forType: .string)
                }
                if block.isExecutable {
                    BarButton(title: "Run", symbol: "play.fill", help: reason ?? "Run these commands in a Workbench on “\(connection?.name ?? "")”",
                              isProminent: true, isDisabled: reason != nil || state == .running) {
                        context.model.run(block, key: key, needs: context.needs, workspace: context.inspector.workspace)
                    }
                }
            }
            .padding(.leading, 10)
            .padding(.trailing, 6)
            .padding(.vertical, 4)
            .frame(minHeight: 30)
            .background(Theme.bar)
            Divider()
            // Code keeps its lines: a long one scrolls sideways rather than wrapping.
            ScrollView(.horizontal) {
                Text(AttributedString(RedisCommandSyntax.attributed(block.code.trimmingCharacters(in: .newlines),
                                                                    catalog: connection.flatMap { RedisCommandKnowledge.shared.catalog(for: $0) }, size: 11)))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: true, vertical: true)
                    .padding(10)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if case .failed(let message)? = state {
                Text(message).font(.db(11)).foregroundStyle(Theme.textSecondary).padding(.horizontal, 10).padding(.bottom, 8)
            }
        }
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.surface))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Theme.divider))
    }
}

/// A tutorial's inline text as an attributed string: emphasis, strong, code, links (into the app as `puggledb:` URLs).
enum RedisTutorialText {
    static func attributed(_ inlines: [RedisTutorialInline]) -> AttributedString {
        var result = AttributedString()
        for inline in inlines { result += attributed(inline) }
        return result
    }

    private static func attributed(_ inline: RedisTutorialInline) -> AttributedString {
        switch inline {
        case .text(let text):
            return AttributedString(text)
        case .emphasis(let inner):
            var text = attributed(inner)
            text.inlinePresentationIntent = .emphasized
            return text
        case .strong(let inner):
            var text = attributed(inner)
            text.inlinePresentationIntent = .stronglyEmphasized
            return text
        case .code(let code):
            var text = AttributedString(code)
            text.inlinePresentationIntent = .code
            text.foregroundColor = Theme.keyNS.swiftUI
            return text
        case .link(let inner, let target):
            var text = attributed(inner)
            if let url = url(for: target) {
                text.link = url
                text.foregroundColor = Theme.accentText
            }
            return text
        case .image(let image):
            return AttributedString(image.alt)
        case .lineBreak:
            return AttributedString("\n")
        }
    }

    /// The URL a link opens: a web page, or a place in the app written back as `puggledb:place?name=value`.
    static func url(for target: RedisTutorialLink) -> URL? {
        switch target {
        case .web(let url): return url
        case .relative: return nil
        case .app(let link):
            func place(_ name: String, _ parameters: [(String, String?)] = []) -> URL? {
                var components = URLComponents()
                components.scheme = RedisTutorialAppLink.scheme
                components.path = name
                let items = parameters.compactMap { name, value in value.map { URLQueryItem(name: name, value: $0) } }
                if !items.isEmpty { components.queryItems = items }
                return components.url
            }
            switch link {
            case .browser(let pattern, let type): return place("browser", [("pattern", pattern), ("type", type)])
            case .workbench(let script): return place("workbench", [("script", script)])
            case .tutorial(let id): return place("tutorial", [("id", id)])
            case .search(let index): return place("search", [("index", index)])
            case .pubSub(let channel): return place("pubsub", [("channel", channel)])
            case .profiler: return place("profiler")
            case .analysis: return place("analysis")
            case .slowLog: return place("slowlog")
            case .commandHelper(let command): return place("helper", [("command", command)])
            case .other(let name, let parameters): return place(name, parameters.sorted { $0.key < $1.key }.map { ($0.key, Optional($0.value)) })
            }
        }
    }
}
