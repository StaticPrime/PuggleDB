import AppKit
import PuggleDBKit
import SwiftUI

/// The pieces the Search area's views share: a field type's badge (the same colors in the index list, the details,
/// the wizard and the builder's palette), section cards, and read-only colored command text.
enum RedisSearchStyle {
    /// A field type's color: the connection colors' hues, darker in light (and the purple and pink lighter in dark), so
    /// its words read at 4.5:1 or more on its badge's tint.
    static func color(_ type: RedisIndexFieldType) -> Color {
        switch type {
        case .text: Theme.dynamic(light: 0x086998, dark: 0x3DC3F2)
        case .tag: Theme.dynamic(light: 0xA84306, dark: 0xFF8B3E)
        case .numeric: Theme.dynamic(light: 0x853FC1, dark: 0xC98FF2)
        case .geo: Theme.dynamic(light: 0x21704A, dark: 0x4CC38A)
        case .geoShape: Theme.dynamic(light: 0x0C6F64, dark: 0x0BD8B6)
        case .vector: Theme.dynamic(light: 0xB0267E, dark: 0xF37FC5)
        }
    }

    /// A field type's symbol.
    static func symbol(_ type: RedisIndexFieldType) -> String {
        switch type {
        case .text: "textformat"
        case .tag: "tag"
        case .numeric: "number"
        case .geo: "mappin.and.ellipse"
        case .geoShape: "skew"
        case .vector: "point.3.connected.trianglepath.dotted"
        }
    }

    /// What a field type is for, in a sentence.
    static func purpose(_ type: RedisIndexFieldType) -> String {
        switch type {
        case .text: "Full-text search: words, phrases, prefixes and fuzzy matches."
        case .tag: "Exact matches on one or more values, such as categories or codes."
        case .numeric: "Numbers, for ranges and sorting."
        case .geo: "A point (longitude,latitude), for searches within a radius."
        case .geoShape: "A point or polygon as WKT, for within, contains, intersects and disjoint searches."
        case .vector: "An embedding, for nearest-neighbor and range searches."
        }
    }
}

/// A field type's badge: TEXT, TAG, NUMERIC, GEO, GEOSHAPE, VECTOR.
struct RedisFieldTypeBadge: View {
    let type: RedisIndexFieldType
    var compact = false
    /// Three or four letters, where a row has several badges.
    var short = false

    private var title: String {
        guard short else { return type.rawValue }
        switch type {
        case .text: return "TEXT"
        case .tag: return "TAG"
        case .numeric: return "NUM"
        case .geo: return "GEO"
        case .geoShape: return "SHAPE"
        case .vector: return "VEC"
        }
    }

    var body: some View {
        let color = RedisSearchStyle.color(type)
        Text(title)
            .font(.system(size: compact ? 9 : 9.5, weight: .semibold, design: .monospaced))
            .foregroundStyle(color)
            .padding(.horizontal, compact ? 4 : 5)
            .padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(color.opacity(0.14)))
            .fixedSize()
            .help(RedisSearchStyle.purpose(type))
            .accessibilityLabel("\(type.displayName) field")
    }
}

/// A section of a panel: a header strip with a title (and things on its right), then its content.
struct RedisSearchSection<Trailing: View, Content: View>: View {
    let title: String
    var symbol: String?
    @ViewBuilder var trailing: () -> Trailing
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                if let symbol {
                    Image(systemName: symbol).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(Theme.onSelection)
                        .accessibilityHidden(true)
                }
                Text(title)
                    .font(.db(11.5, .semibold))
                    .foregroundStyle(Theme.onSelection)
                Spacer(minLength: 4)
                trailing()
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 26)
            .background(Theme.selection.opacity(0.7))
            content()
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Theme.canvas))
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Theme.divider))
    }
}

extension RedisSearchSection where Trailing == EmptyView {
    init(title: String, symbol: String? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.init(title: title, symbol: symbol, trailing: { EmptyView() }, content: content)
    }
}

/// Search commands to read: colored, selectable, wrapped (or scrolled sideways).
struct RedisSearchCommandText: NSViewRepresentable {
    let text: String
    var wraps = true
    var fontSize: CGFloat = 11.5

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = !wraps
        scroll.borderType = .noBorder
        scroll.clipsToBounds = true
        guard let textView = scroll.documentView as? NSTextView else { return scroll }
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 4, height: 5)
        textView.usesFindBar = true
        textView.setAccessibilityLabel("Command")
        if !wraps {
            textView.textContainer?.widthTracksTextView = false
            textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            textView.isHorizontallyResizable = true
        }
        show(text, in: textView)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let textView = scroll.documentView as? NSTextView, textView.string != text else { return }
        show(text, in: textView)
    }

    private func show(_ text: String, in textView: NSTextView) {
        textView.string = text
        if let storage = textView.textStorage { RedisSearchSyntaxColors.color(storage, font: Theme.codeFont(fontSize)) }
    }
}

/// A removable chip: a field to return, a tag value, a property.
struct RedisSearchChip: View {
    let text: String
    var tint: Color = Theme.onFieldChip
    var background: Color = Theme.fieldChip
    var remove: (() -> Void)?

    var body: some View {
        HStack(spacing: 3) {
            Text(text.isEmpty ? "(empty)" : text)
                .font(.code(11.5, .medium))
                .foregroundStyle(text.isEmpty ? Theme.textTertiary : tint)
                .lineLimit(1)
            if let remove {
                Button(action: remove) {
                    Image(systemName: "xmark").font(.system(size: 7.5, weight: .bold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(tint.opacity(0.7))
                .help("Remove “\(text)”")
                .accessibilityLabel("Remove \(text)")
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(Capsule().fill(background))
    }
}

/// Lays chips out in rows, wrapping as the width runs out.
struct RedisSearchFlow: Layout {
    var spacing: CGFloat = 5

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var widest: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width {
                y += rowHeight + spacing
                x = 0
                rowHeight = 0
            }
            x += size.width + spacing
            widest = max(widest, x - spacing)
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: min(widest, width), height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX {
                y += rowHeight + spacing
                x = bounds.minX
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

extension RedisSearchStyle {
    /// Copies text to the pasteboard.
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// A label with its title, or only its icon where the bar is narrow.
struct RedisSearchLabelStyle: LabelStyle {
    var showsTitle: Bool

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon
            if showsTitle { configuration.title }
        }
    }
}
